import { isEffortOption } from "./heldOptions";
import { HOOK_RUN, hookRunOf } from "./conversation/hookRun";
import type { InspectorHistory } from "./InspectorTiming";
import type { BrowserWorkspaces } from "./browser/workspaces";
import { noteWireFrame } from "./hiddenRebuild";
import {
  browserDeviceError,
  browserDeviceIsCurrent,
  connectBrowserDevice,
  invalidateBrowserDevice,
  noteBrowserChatRefusal,
  prepareBrowserDevice,
  browserSignInNeeded,
  subscribeBrowserSignIn,
  type BrowserDeviceIdentity,
} from "./browserDevice";
import { pageAttention } from "./attention";
import { ScrollStormGate } from "./direct/scrollStormGate";
import { pageScrollQuiet } from "./scrollQuiet";
import { replyRowKey } from "./replyRowKey";
import { sentFrom, type SentFrom } from "./conversation/sentFromHarness";
import { stuckAttention } from "./loopEpisode";
import { markAgentProgressSource } from "./subagents/agentProgressSource";
import type { RaceRecord, RaceStart } from "./races/model";
import { approvedPlanOf } from "./approvedPlan";
import { UNKNOWN_AUTH, type SessionAuthQuery } from "./sessionAuth";
import { sameJson } from "./sameJson";
import { ChatDeltas, isDeltaGap, type DeltaGap } from "./chatDeltas";
import { autoResumeAttempt, autoResumeStatus } from "./autoResumeStatus";
import { autoSessionOf, type AutoSession } from "./autoSession/autoSession";
import { leftoverShown, type LeftoverAction, type LeftoverShown } from "./autoSession/leftover";
import { readCapacityWait } from "./capacityWait";
import { extraFoldersParam, summaryExtraFolders, type ExtraFolderDraft } from "./extraFolders";
import { parseJsonObjectFrame } from "../../protocol/jsonFrame";
import { isRetryContinuation, subagentRetryNotice } from "./subagents/retryState";
import { CACHE_EXPIRY_REASON, isCacheCompaction } from "./conversation/cacheCompaction";
import type { SwitchPort } from "./harnessSwitch";
import { OlderPageDelay } from "./conversation/olderPageDelay";
import { answeredBy, promptAuthor, queuedAuthor, type Participant } from "./multiplayer/participants";
import { TurnPreviews, previewFromEvents, turnPreviewParams } from "./direct/turnPreviews";
import { isPersonSteerEvent } from "./direct/personSteer";
import {
  dedupPromptHeadsByPromptId,
  mergeWithoutDuplicateSteers,
  omitPromptIds,
  omitPromptSeqs,
  type InternalPromptHead,
} from "./direct/promptHeadDedup";
import type {
  AcpmuxActivity,
  AcpmuxModelCall,
  AcpmuxPermission,
  AcpmuxSecretAsk,
  AcpmuxSessionOffer,
  AcpmuxBackgroundState,
  AcpmuxBackgroundTurn,
  AcpmuxBackgroundReaction,
  AcpmuxBackgroundSource,
  AcpmuxContextBreakdown,
  AcpmuxRow,
  AcpmuxSessionStart,
  AcpmuxSnapshot,
  MissingSessionReason,
  PromptContentPart,
  QueueEdit,
  QueuedPrompt,
  PromptDelivery,
  TurnTokenSplit,
  AcpmuxRecap,
} from "./model";
import {
  PROMPT_PENDING_AFTER_MS,
  QUEUED_MESSAGE,
  sentByPerson,
  SINCE_DIVIDER,
  TURN_RETRY,
  type AcpmuxSince,
  type AcpmuxTurnRetry,
} from "./model";
import {
  addSplit,
  antigravityOutputTokens,
  antigravityTokenSplit,
  antigravityTurnUsage,
  callTokenSplit,
  maxSplit,
  NO_TOKENS,
  resultTokenSplit,
} from "./tokenSplit";
import { continuesTurn } from "./turnStart";
import { hostIsReconnecting, jitteredDelay, lostRetryDelay } from "./hostRetry";
import { KeptRowKeys } from "./rows/keptKeys";
import { SELF_RESEND_FIRST_MS, SELF_RESEND_MAX_MS, sendsHeldForHost, untilHostAnswers } from "./sendWhenReady";
import { mergeModelCatalog } from "./modelCatalog";
import { commandsFromUpdate, type SlashCommand } from "./slashCommands";
import { hasInlineMarks, promptBlocks, takesAudio, type ComposerAttachment } from "./attachments";
import { carryInline, recordedPromptParts, restoreInline } from "./inlinePrompt";
import { fitPromptBudget, promptBudgetFor, uploadsToFit } from "./promptBudget";
import type { SendPrompt, SendUploadResult } from "./sendUploads";
import { liftInlineImages } from "./inlineImages";
import { primeSentImages, withSentShapes } from "./conversation/imageEntries";
import { resentAttachments } from "./pastedText";
import { withoutFrames } from "./composer/videoPrompt";
import { isBehindSend, sendBehind, settleAllBehindSend } from "./composer/sendBehind";
import { PeerStateEvents } from "./peerStateEvents";
import {
  peerCloudRegistriesFromStatus,
  peerAgentLoginFromStatus,
  peerConnectedFromStatus,
  peerKindsFromStatus,
  peerGroupsFromStatus,
  peerLinksFromStatus,
  peerStatesFromStatus,
} from "./environments";
import type { PeerLinkDetail } from "./linkState";
import { readComposerStatus } from "./composerStatusModel";
import { peerResourcesFromStatus } from "./machineResources";
import {
  type ChatOpenRefusal,
  chatOpenRefusal,
  type ChatUnavailable,
  chatUnavailable,
  type PeerStatus,
  peerStatusFromStatus,
} from "./chatUnavailable";
import { resolvedTarget, whenIdle } from "./conversation/sessionRefs";
import { isNews, isOthersNews } from "./conversation/sinceNews";
import { noteReplaced } from "./sessionIndex";
import { onlyOtherChatsTicked } from "./otherChatsLive";
import {
  formerNamesOf,
  hostKind,
  sessionEntry,
  sessionTitle,
  summaryActivityAt,
  text,
  type AcpmuxSessionEntry,
} from "./sessionList";
import { sameUsageStats, type SessionUsageStats } from "./usageStats";
import { usageLimitsOf } from "./usageLimits";
import { clampRunning, subsessionLimits } from "./subsessionLimits";
import { forkHistoryTail, sameForkHistory } from "./forkTail";
import { FORK_OP, servesOperation } from "./operations";
import { postNative } from "./native";
import {
  COMMANDS_KIND,
  CONFIG_KIND,
  PRESET_APPROVAL_KINDS,
  SECRET_KINDS,
  SETTLED_ATTACH_CAPABILITY,
  USAGE_KIND,
  attachedDetail,
  OPEN_PAGE_BYTES,
  forwardAttachRefused,
  plainAttach,
  settledAttachFailed,
} from "./attachParams";
import { initializeParams } from "./initializeParams";
export { SETTLED_ATTACH_CAPABILITY, attachedDetail, settledAttachFailed } from "./attachParams";
import { ChatSource, HOLD_ATTACH_CAPABILITY } from "./rows/chatSource";
import { HOLD_RECORDS_PER_KIND, holdAttach, holdAttachRefused, holdReads } from "./rows/holdKinds";
import {
  forgetTail,
  keptEvents,
  keptTail,
  olderThanShown,
  KEPT_EVENTS,
  type KeptTail,
  readHostTail,
  readAheadTail,
  rememberReadAhead,
  rememberTail,
  shareReadAhead,
  hostTailOf,
  type TailHandOver,
  trimTailCacheForHidden,
} from "./tailCache";
import { HOVER_RECENT, HoverPrefetch, type HoverOptions } from "./hoverPrefetch";
import { type PeerCopy, PEER_COPY_READ_MS, peerBack, peerCopyTail, peerDown, sameGeneration } from "./peerCopy";
import { readSummaryCheckpoint } from "./changes/turnCheckpointSource";
import { HandoffClient } from "./handoff/client";
import { PermissionGroupClient } from "./permissions/client";
import { cancelledKey, questionFromPermission, summaryLines, type AgentQuestion } from "./question/model";
import { cancelledArgs, decidedQuestion, QUESTION_RECORD } from "./question/record";
import { deliverQuestionKeyRequest, isQuestionKeyRequest } from "./question/keyReply";
import { DECISION_TEXT, PERMISSION_RECORD, permissionDecision } from "./permissions/record";
import { isNotification, typedRequest } from "./protocol/client";
import type { AcpmuxRequestName, AcpmuxRequests } from "./protocol/generated/methods";
import type { LastReturn, SessionChanged, SessionSummary } from "./protocol/generated/types";
import { PERMISSION_GROUP_OPS, supportsPermissionGroups, type PermissionDecision } from "./permissions/protocol";
import { AcpmuxRpcError, supportsHandoff } from "./handoff/protocol";
import { sessionEnforcement } from "./handoff/review";
import type { HandoffReviewInput } from "./handoff/review";
import { acpWire, redactEndpoint, type AcpWireLog } from "./wire";
import { noteTranscriptReplace } from "./flickerLog";
import { chatPerfCapture } from "./chatPerfCapture";
import { acpmuxPerf, type PerfTransport } from "./perf";
import { actionTrace, FRAME_FLOOR_US, LOCAL_ROUND_TRIP_FLOOR_US, traceparentOf } from "./actionTrace";
import { BUSY_TRIES, busyDelay, RequestBudget, waitsForSlot } from "./requestBudget";
import { translate } from "./i18n";
import { actionRefusal } from "./actionRefusal";
import { bgDoneNotice, bgDoneStarted } from "./conversation/bgDoneNotice";
import { approvePlan, clearPlanScope, editPaths, rememberPlanEdit } from "./planScopeDriftStore";
import { OFFER_RESULT, offersShown } from "./offer/offersShown";
import {
  cliHost,
  incomingPrompt,
  recordedAgentText,
  type IncomingContext,
  type IncomingMessage,
} from "./conversation/incomingMessage";
import { automatedNotice, noticeRowText, shownNoticeBody } from "./conversation/agentNotice";
import { inboxMessages, inboxText, type InboxMessage, type InboxNotice } from "./conversation/inboxNotice";
import { newerSurge, surgeCounts, surgeOfEvent, type SurgeHold } from "./conversation/surgeHold";
import { recapDismissed, rememberRecapDismissed } from "./conversation/recapDismissed";
import { movedFromRecord } from "./conversation/movedDividerModel";
import { startedCardsShown } from "./started/startedSessions";
import { PLAN_BUILD_KIND } from "./planBuild/planBuild";
import { PlanBuildRows } from "./planBuild/planBuildRows";
import { OfferChildren } from "./offer/offerChildren";
import { resolveOfferStart, type OfferPicks } from "./offer/offerChoice";
import { errorMessage, startCancelled, knownRefusalText, switchFailedText } from "./transportErrors";
import { failedSendText, heldSendNotice, retryHelps, sendCause, sendRetriesItself } from "./sendFailure";
import {
  isLostConnection,
  lostPrompt,
  promptResendNotice,
  resendRefusalError,
  type LostPrompt,
  type PromptResendNotice,
} from "./lostPrompt";
import { noteHandedBack, promptRecorded } from "./handedBack";
import { unanswered, type UnsentPromptRecord, type UnsentPromptStore } from "./unsentPrompts";
import {
  SessionPageError,
  SessionPager,
  withUsage,
  LIST_FOLLOW_CAPABILITY,
  USAGE_CAPABILITY,
  allSessionsWanted,
  onWantAllSessions,
  inNewestOrder,
  wantAllSessions,
  withSession,
} from "./sessionPages";
import { isWarmableCwd } from "./warmFolders";
import {
  isCodexSleep,
  isCompletedPlumbingTool,
  isMuseTodoCall,
  isTodoToolCall,
  isPlumbingCall,
  showsNothing,
  withAwaitingCall,
} from "./hiddenTools";
import { SubagentFold, subagentsLeft, subagentStops, type SubagentStopReason } from "./subagents/subagentFold";
import { WORKSPACE_CONTEXT } from "./workspaceContext";
import { toolMentionContext, toolMentionsIn } from "./toolMentions";
import { sentWords } from "./computerUse/computerUseState";
import { promptContext } from "./composer/videoTranscript";
import { promptSurfaceMeta } from "./surfaces/promptSurface";
import { BOOKMARKS_KIND, bookmarksHeard } from "./threadMinimap/bookmarks";
import { type StartMode, fullAccessTicket, rememberFullAccess, startModeChanged } from "./startMode";
import { harnessModeName, highestMode } from "./harnessModes";
import { openCodePolicy } from "./openCodePolicy";
import { insertRunChange, type RunChange, sessionStartOf } from "./conversation/sessionStart";
import { reduceAgentPair } from "./conversation/agentPairs";
import { pasteRanges } from "./conversation/promptCollapse";
import {
  BACKGROUND_TURN,
  backgroundTurnRecord,
  backgroundTurnRowId,
  isQuietReply,
  saysNothing,
} from "./conversation/backgroundTurns";
import { backgroundReactionLook, reactsOnCall } from "./conversation/backgroundReaction.experiment";
import { experimentArm } from "../../experiments/experiment";
import { AskTracker, pendingReader, SIDE_SESSION_METHOD } from "./needsYou/asks";
import { BTW_INLINE_HERE } from "./btwCapability";
import { chatTools, toolApplied, type ToolApplied } from "./summary/chatTools";
import { taskGoal } from "./goal";
import { cloudV2Admission, cloudV2Meta, type CloudV2Meta, type CloudV2Refusal } from "./cloudV2";
import { cloudInference } from "./cloudV2Inference";
import { cloudV2Meta as cloudV2MoveMeta, type CloudV2Meta as CloudV2MoveMeta } from "./cloudV2Moves";
import { shownPresence } from "./multiplayer/livePresenceModel";
import { PresenceClient } from "./multiplayer/presenceClient";
import { recordedConversationEvents } from "./conversation/exportEvents";
import { parseSessionIcon } from "../shared/harnessIcons";
import { liveModes, permissionModes } from "./permissionModes";
import { sendDrawsBeforeAsks } from "./sendDrawsFirst.experiment";
import { STALL_CHECK_MS, type StallCause, quietDelay, stallLine, stallTiming } from "./stallLog";
import { hostTurn, hostTurnState } from "./hostTurnState";
import { bridgedWatch, heldByTerminal, terminalWatch } from "./watchBannerModel";
import type { PlanBuildReply, PlanBuildTarget, PlanCompareReply } from "./permissions/planBuild";
import {
  MEMORY_OFFER,
  memoryOfferFromRecord,
  memoryRequestFailed,
  memoryRequestStarted,
  memoryRowId,
  settleMemoryOffer,
} from "./conversation/memoryInbox";
import { withAttachmentRetries } from "../../pages/shared/attachmentRetry";
import { readTurnShots, type TurnShotPair } from "./turnChanges/turnShots";
import type { CustomizeRun, RunResult, ShareRun } from "./conversation/customizeRun";
import {
  frameFullParams,
  latestFrameParams,
  pictureOf,
  readFrames,
  readLatest,
  TURN_FRAMES_CAPABILITY,
  TURN_FRAMES_METHOD,
  turnFramesParams,
  type TurnFrame,
} from "./liveFrames/turnFrames";
import { showsChatSnapshot } from "./chatSnapshot/live";
import { keyFrame } from "./schedule/keyFrame";
import { afterNextPaint } from "./afterNextPaint";
import { PromptHeads, REPLY_HEAD_CHARS } from "./promptHeads";
import { ADMISSION_WAITING_METHOD, PLACE_CHAT_METHOD } from "./autoWhereModel";
import { noteDeviceKinds } from "../../ui/deviceKinds";
import {
  PRESET_APPROVAL,
  PresetApprovalFold,
  presetApprovalAsk,
  presetApprovalClosed,
  presetApprovalDecision,
  presetApprovalFailed,
  presetApprovalSending,
  type PresetApproval,
  type PresetApprovalChange,
  type PresetApprovalOutcome,
} from "./conversation/presetApproval";
import {
  type AcpmuxHostConfig,
  type AcpmuxAdopt,
  newSessionHost,
  newSessionParams,
  liveDetails,
  adoptedBy,
  type OpenSocket,
  tokenProtocols,
  BRIDGE_URL,
  type GitRoute,
} from "./direct/hostConfig";
import {
  readTurnRetry,
  type EventRecord,
  records,
  startsTurn,
  replySegment,
  mergeEventRecords,
  prependOlderEventRecords,
  sessionUpdate,
  heldMapBySeq,
  heldBySeq,
  journalEndOf,
} from "./direct/records";
import {
  OLDER_REST_WINDOW_TURNS,
  OLDER_WINDOW_TURNS,
  TURN_WINDOW_CAPABILITY,
  TurnWindowCursors,
  windowReplyAsPage,
} from "./direct/turnWindow";
import { composerSettingsSnapshot } from "./composerSettings";
import {
  OLDER_PAGE_RECORDS,
  HELD_KEPT,
  HELD_IN_VIEW,
  HELD_RECORDS,
  HELD_RETRY,
  type HeldSplit,
  FOLD_TURN_KEYS,
  FOLD_LIVE_KEYS,
  firstHeldFrom,
  heldAtOrBefore,
  spanCut,
  rebuildCut,
  newerCut,
  midTurnCut,
  endsTurnBefore,
  mergeIntoHeld,
  applySupersededMessage,
} from "./direct/heldRecords";
import {
  textOnlyContent,
  streamedCallKey,
  endsStreamedCalls,
  thinnedRecords,
  withoutSupersededContent,
  cutAfter,
  thinStreamedOutputs,
} from "./direct/streamedOutputs";
import {
  objectValue,
  callDescription,
  initialSession,
  mergeToolItem,
  readClaims,
  textFromContent,
  appendThought,
  withRecipient,
} from "./direct/toolItems";
import { permissionFromMessage } from "./direct/permissions";
import { HIDDEN_SEALED_PAGES_MAX_BYTES, SealedPages, type SealedPageAsk } from "./direct/sealedPages";
import { trimTurnRenderCacheForHidden } from "./conversation/turnRenderCache";
import { trimWholeParsesForHidden } from "./conversation/incrementalMarkdown";
import { trimReplyImageCacheForHidden } from "./chips/replyImageModel";
import { trimTextLinksCacheForHidden } from "./chips/paths";
import { trimReplyFoldersCacheForHidden } from "./chips/replyFolders";
import { trimTurnCheckpointsForHidden } from "./changes/useTurnCheckpoints";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "../../ui/spinnerClock";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { ownQueue } from "./conversation/queuedMessages";
import {
  queuedEntry,
  withSystem,
  systemKindOf,
  keepStopHold,
  holdOf,
  queuedMessage,
  queuedInbox,
  recordImages,
  attachedImages,
  queuedInlineParts,
  deliveryTiming,
  DELIVERY_RANK,
  deliveryHop,
  refusalMessage,
  retireRefusedSteer,
  priorPromptKey,
  failedSteerDelivery,
  mergeQueue,
  sentPromptShape,
  settleOptimisticPrompt,
  promptImages,
} from "./direct/queue";
import { OrderedRows } from "./direct/orderedRows";
import { type SubagentListing, subagentListing } from "./backgroundTasks/listedSubagents";
import { isTrustRefusal, type TrustRefusal, type TrustRoute, trustRefusal } from "./direct/refusals";
import { normalizeFolderProfiles } from "./direct/catalog";
import { modelSwitchNames } from "./modelSwitch";
import {
  COMPACTION_REPEAT_WINDOW,
  stillRunning,
  compactionOf,
  sessionOffer,
  offerResult,
  type BackgroundUpdate,
  backgroundNoticeLabel,
  backgroundTask,
} from "./direct/sessionUpdates";
export {
  newSessionHost,
  newSessionParams,
  adoptedBy,
  ACPMUX_PROTOCOL,
  tokenProtocols,
  BRIDGE_URL,
} from "./direct/hostConfig";
export type { AcpmuxHostConfig, AcpmuxAdopt, OpenSocket, GitRoute } from "./direct/hostConfig";
export {
  readTurnRetry,
  replySegment,
  mergeEventRecords,
  prependOlderEventRecords,
  journalEndOf,
  heldBySeq,
} from "./direct/records";
/// Grace before a prompt with no turn_started (`promptAwaitsStart`) lets the chat go idle;
/// turn_started follows a wake within ms.
/// A prompt that is the harness's /compact, with or without instructions (conversation/turns.ts `compactPrompt`).
const COMPACT_PROMPT = /^\/compact(?:\s|$)/;
const PROMPT_START_GRACE_MS = 3_000;
export type { EventRecord } from "./direct/records";
export {
  REBUILD_WINDOW,
  HELD_KEPT,
  HELD_RECORDS,
  firstHeldFrom,
  heldAtOrBefore,
  spanCut,
  rebuildCut,
  newerCut,
  midTurnCut,
  mergeIntoHeld,
  applySupersededMessage,
} from "./direct/heldRecords";
export { withoutSupersededContent, cutAfter, thinStreamedOutputs } from "./direct/streamedOutputs";
export {
  initialSession,
  toolDiffs,
  inputDiffs,
  mergeToolItem,
  withRecipient,
  callDescription,
  shellCommand,
  readClaims,
  textFromContent,
  appendThought,
} from "./direct/toolItems";
import { unknownParamRefused, withoutParam } from "./relaySkew";
import { askNextPick, type RouteOffer, type RuleChange, type RuleOutcome, type RulePick } from "./pickRule";
export { permissionFromMessage, permissionDiffs, permissionPlan } from "./direct/permissions";
export {
  queuedMessage,
  queuedInbox,
  attachedImages,
  queuedInlineParts,
  deliveryTiming,
  deliveryHop,
  mergeQueue,
  sentPromptShape,
  sentRowContent,
  settleOptimisticPrompt,
} from "./direct/queue";
export { OrderedRows } from "./direct/orderedRows";
export { isTrustRefusal, trustRefusal, harnessRefusal, harnessBlock } from "./direct/refusals";
export type { TrustRefusal, TrustRoute, HarnessBlock } from "./direct/refusals";
export { normalizeFolderProfiles, catalogModel, normalizeCatalog } from "./direct/catalog";
export { backgroundTask } from "./direct/sessionUpdates";

export { initializeParams, FRAME_CODEC } from "./initializeParams";

/// Cap above acpmux's largest message (31 MiB).
const MAX_INFLATED_BYTES = 64 << 20;

/// Compress only the `/app/` shell's own WebSocket to a remote daemon, with native zlib; loopback gains nothing.
export function frameCompression(host: Pick<AcpmuxHostConfig, "transport" | "endpoint">): boolean {
  if (host.transport !== "acpmux-websocket" || !host.endpoint) return false;
  if (typeof DecompressionStream !== "function") return false;
  let hostname: string;
  try {
    hostname = new URL(host.endpoint).hostname.toLowerCase();
  } catch {
    return false;
  }
  return !(hostname === "localhost" || hostname === "[::1]" || hostname === "::1" || hostname.startsWith("127."));
}

/// Decodes a compressed Binary frame to JSON text natively.
export async function inflateFrame(data: ArrayBuffer | ArrayBufferView | Blob): Promise<string> {
  const blob = data instanceof Blob ? data : new Blob([data as BlobPart]);
  const reader = blob.stream().pipeThrough(new DecompressionStream("deflate")).getReader();
  const decoder = new TextDecoder();
  let text = "";
  let bytes = 0;
  // ends: finite blob, or throws at the cap
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return text + decoder.decode();
    bytes += value.byteLength;
    if (bytes > MAX_INFLATED_BYTES) {
      void reader.cancel();
      // l10n-allow: an internal protocol error, not shown
      throw new Error("compressed frame too large");
    }
    text += decoder.decode(value, { stream: true });
  }
}

type Session = Record<string, any> & { sessionId: string };
type Reply = {
  id: number | string;
  result?: any;
  error?: { message?: string; code?: unknown; data?: unknown };
};
type Notification = { method: string; params?: any };
/// An adopt whose `session/new` is not answered yet (`adoptChat`).
type PendingAdopt = {
  adopt: AcpmuxAdopt;
  /// The selection the adopt runs for: the one it started on, then the one its early draw made.
  /// Another value on the client means the person moved on.
  generation: number;
  /// The chat acpmux showed before its harness was up (`adoptShown`), and its select.
  shown?: { sessionId: string; selected: Promise<string | undefined> };
  /// acpmux removed the chat drawn early (its start failed) and the pane left it.
  left?: boolean;
  /// Settles when the adopt is over: resolves once the tab keeps the chat, rejects on any other end.
  /// A send or draft request for the chat drawn early waits on it (`adoptStarting`).
  over: Promise<void>;
  /// Ends `over`, once: the first call wins.
  settle: (started: boolean) => void;
};
/// `PendingAdopt`'s `over` and its `settle`. The rejection carries no words for the person: the pane
/// says why itself (`adoptFailed`). One nobody waits on is not reported as unhandled.
function adoptOver(): Pick<PendingAdopt, "over" | "settle"> {
  let settle!: (started: boolean) => void;
  const over = new Promise<void>((resolve, reject) => {
    settle = (started) => (started ? resolve() : reject(new Error("adopt.notStarted")));
  });
  over.catch(() => undefined);
  return { over, settle };
}
type Listener = (snapshot: AcpmuxSnapshot) => void;
type HiddenTurnListener = (state: {
  sessionId?: string;
  isWorking: boolean;
  turnsEnded: number;
  completedSeq?: number;
}) => void;
/// Shared; snapshots equal by identity.
const NO_CATALOG: AcpmuxSnapshot["catalog"] = Object.freeze([]) as unknown as AcpmuxSnapshot["catalog"];

/// Lets acpmux warm a likely-next adapter.
export const PREWARM_METHOD = "_acpmux/prewarm";
/// newProject.ts, project_new.rs
export const PROJECT_NEW_METHOD = "_acpmux/project_new";
/// reconnectMcp; in `initialize` where served.
export const MCP_RECONNECT_METHOD = "_acpmux/mcp/reconnect";

/// Cap on `readRunningLimit` retries when overtaken: covers attach+record, never loops.
const LIMIT_READS = 3;
/// `readMissedAfterLag` retry waits: ~15 s total, then the pane fails.
const LAG_RETRY_MS = [250, 500, 1_000, 2_000, 4_000, 8_000];
/// `readRewoundTail`: page size and page cap for a journal that went back; past it the pane
/// holds the rest as the machine has it.
const REWIND_PAGE = 400;
const REWIND_PAGES = 25;
/// `repairTurns` reads (`afterSeq`, `endSeq`]; `epoch`: rewind count when asked (`rewindEpoch`).
type TurnRepair = {
  sessionId: string;
  generation: number;
  epoch: number;
  afterSeq: number;
  endSeq: number;
  attempt: number;
};
/// `checkStall` waits on a lag read this long (retries + margin): a reply lost to a replaced
/// acpmux can't stall recovery.
const LAG_READ_HOLDS_STALL_MS = LAG_RETRY_MS.reduce((sum, ms) => sum + ms, 0) + 5_000;
/// `scheduleReconnect` cap: after sleep or offline, retry within this, not hours. A wake
/// (`online`, page shown) calls `reconnectNow`.
const RECONNECT_MAX_MS = 10_000;
/// `queueWithdrawn` cap.
const QUEUE_WITHDRAWN_KEPT = 16;
/// A `usage_update` acpmux marks as a model call's (claude_stdio/inbound.rs, message_delta) adds
/// `outputTokens` to its turn, subagents included. Other usage records are held context (not summed).
const isCallUsage = (update: any) => update?._meta?.acpmux?.call === true;
/// A call's send/return times, daemon unix ms like `at` (claude_stdio/model_calls.rs); none if
/// old daemon or unreadable.
const modelCallTiming = (update: any): AcpmuxModelCall | undefined => {
  const timing = update?._meta?.acpmux?.timing;
  const first = Number(timing?.firstTokenAt);
  const last = Number(timing?.lastTokenAt);
  if (!Number.isFinite(first) || !Number.isFinite(last) || last < first) return undefined;
  const request = Number(timing?.requestAt);
  return {
    ...(Number.isFinite(request) && request <= first && { requestAt: request }),
    firstTokenAt: first,
    lastTokenAt: last,
    ...(timing?.thought === true && { thought: true as const }),
  };
};
/// Output tokens; older daemons' `used` is context, never output, so ignored.
const callOutputTokens = (update: any): number | undefined => {
  const value = Number(update?.outputTokens ?? update?.output_tokens);
  return Number.isFinite(value) && value >= 0 ? value : undefined;
};
/// Claude Code /context breakdown, if sent.
const contextBreakdownOf = (value: any): AcpmuxContextBreakdown | undefined =>
  value && typeof value === "object" && Array.isArray(value.categories) ? value : undefined;
/// Setup context (system prompt, tools, memory) from `_meta.acpmux.setup`, if within
/// `used`; else the ring card draws one bar.
const usageSetup = (update: any, used: number): number | undefined => {
  const setup = Number(update?._meta?.acpmux?.setup);
  return Number.isFinite(setup) && setup > 0 && setup <= used ? setup : undefined;
};
const SESSION_INFO_KIND = "session_info_update";
/// Prompt guess (claude_stdio/prompt_suggestions.rs), null retracts; never a row. Live
/// "transcript" only (hub/paging.rs `matches_live`, #33085).
const SUGGESTION_KIND = "prompt_suggestion";
/// Model change row (SessionStartNote.tsx); id + init seq.
const SESSION_START_ROW = "session-start";
/// Model id minus `[1m]`, to compare with the init line's.
const baseModel = (model: string | undefined) => model?.replace(/\[1m\]$/i, "");
/// A turn opener (not a steer); older pages split before one.
/// `readPromptIndex` state: heads once all pages answered, `read` in flight, `tries` and retry time.
type PromptIndexRead = {
  sessionId: string;
  generation: number;
  /// As columns (promptHeads.ts).
  heads?: PromptHeads;
  /// Surviving steer heads' `promptId -> seq` in `heads` (empty on steer-free chats): lets
  /// `shownEarlierPrompts`/`shownLaterPrompts` drop a carried steer across page cuts without
  /// indexing all 50k promptIds on open.
  steerByPromptId?: Map<string, number>;
  failed?: boolean;
  read?: Promise<boolean>;
  cancel?: () => void;
  tries: number;
  retryAt: number;
  /// Pages read so far, newest first: the open reads one (`readPromptIndex` `whole` false).
  pages?: InternalPromptHead[][];
  /// Where the next older page starts while the index is read only in part: the rail's ask
  /// (`loadPromptIndex`) reads the rest; the open never does.
  olderCursor?: number;
};
/// Prompt index read deadline; a peer's is 30 s (`peer_forward.rs`).
/// How long a chat waits to run its conversation again after it asked the app to take it back from a terminal
/// (`takeOver`): acpmux gives the terminal's agent 8 s to save and exit (`hub/terminal_owner.rs`), then the
/// chat's own agent starts and loads the conversation.
const HELD_TAKE_BACK_MS = 25_000;
const PROMPT_INDEX_DEADLINE_MS = 35_000;
/// Failed read back-off × reads, capped: a card open on a pending tick keeps asking (threadMinimap/indexRetry.ts).
const PROMPT_INDEX_RETRY_MS = 2_000;
const PROMPT_INDEX_RETRY_CAP_MS = 8_000;
/// Auto read cap; a hover reads past it.
const PROMPT_INDEX_TRIES = 3;
/// Shared empty list keeps the rail's memo.
const NO_EARLIER_PROMPTS = PromptHeads.EMPTY;

/// A prompt this soon after a decline answers it; the hat sends it one round trip after.
const ANSWERED_IN_CHAT_MS = 10_000;
/// Skipped or cancelled with no reject; not a Stop or acpmux end.
const declined = (question: AgentQuestion) =>
  question.state.kind === "cancelled" && (question.state.reason === undefined || question.state.reason === "skipped");
const inChat = (question: AgentQuestion): AgentQuestion => ({
  ...question,
  state: { kind: "cancelled", reason: "answeredInChat" },
});

/// Binary search: has `seq`.
/// An indexed page (`mergeIndexedPage`) holing above `tailStart` drops an open last turn when
/// an ended post-`target` turn starts before it, for `fillIndexedGaps` to read whole (not
/// running). Kept whole if it meets held records or no post-target turn ends.
function wholeTurnsAboveHole(page: readonly EventRecord[], target: number, tailStart: number): EventRecord[] {
  const sorted = [...page].sort((a, b) => a.seq - b.seq);
  if (!Number.isFinite(tailStart) || sorted.at(-1)!.seq + 1 >= tailStart) return sorted;
  if (sorted.at(-1)!.dir === "mux" && sorted.at(-1)!.kind === "turn_result") return sorted;
  for (let at = sorted.length - 1; at > 0 && sorted[at]!.seq > target; at -= 1)
    if (startsTurn(sorted[at]!) && endsTurnBefore(sorted, at)) return sorted.slice(0, at);
  return sorted;
}

const holdsSeq = (events: readonly EventRecord[], seq: number) => {
  let low = 0;
  let high = events.length;
  // ends: range halves each step
  while (low < high) {
    const mid = (low + high) >>> 1;
    if (events[mid]!.seq < seq) low = mid + 1;
    else high = mid;
  }
  return events[low]?.seq === seq;
};

/// Chief-sent prompts: optchat-chief ids them `optchat-<kind>:…` (`subagents.rs`
/// PROMPT_PREFIX) so the pane credits the Chief. `optchat:…` and typed prompts aren't marked.
const sentByChief = (msg: { promptId?: unknown }) =>
  typeof msg.promptId === "string" && msg.promptId.startsWith("optchat-");

/// `rebuildHeld`'s rows after a rail jump.
const NO_ROWS: ReadonlyMap<string, AcpmuxRow> = new Map();

/// acpmux maxBytes caps (`OPEN_PAGE_BYTES`, attachParams.ts); 400-record pages were slow (Leo, 2026-11-10: "the infinite scrolling does kind
/// of work, but it's too slow. It needs to do more. It needs to do a lot").
/// First paint: covers complete recent turns on frame 1 (fits settled-view.json MAX_RECORDS)
/// so long trajectories open without truncated mid-turn jumps; older history backfills right after.
export const FIRST_PAGE_BYTES = 256 * 1024;
export const FIRST_PAGE_RECORDS = 400;
/// Whether an open's page may have been cut by first-page bounds: FIRST_PAGE_RECORDS, or a quarter
/// of FIRST_PAGE_BYTES (the daemon stops before the crossing record). Smaller: nothing to backfill.
export function firstPageCut(page: readonly { msg?: unknown }[]): boolean {
  if (page.length >= FIRST_PAGE_RECORDS) return true;
  let bytes = 0;
  for (const event of page) {
    bytes += JSON.stringify(event).length;
    if (bytes >= FIRST_PAGE_BYTES / 4) return true;
  }
  return false;
}
/// Max wait for idle before backfill.
const BACKFILL_IDLE_MS = 80; // motion-allow: a requestIdleCallback timeout for paging, not motion
const OLDER_PAGE_BYTES = 2 * 1024 * 1024;
/// Non-scrolling older ask (`loadOlder` `rising` false) reads a full 1 MiB page so background
/// backfill brings complete older turns in one round trip.
export const OLDER_REST_PAGE_BYTES = 256 * 1024;
export const OLDER_REST_PAGE_RECORDS = 400;
/// `loadPromptIndex` cap: with `includeReplies: false`, 2 MiB carries ~10,000 prompt heads in one RPC.
const PROMPT_INDEX_BYTES = 2 * 1024 * 1024;
/// `readOlderAhead`: next top ask answers from memory.
const OLDER_AHEAD_PAGES = 4;
/// `loadThrough` parallel pages, one stretch each (`readWindow`): a far jump costs ~one round trip.
const WINDOW_PARALLEL_PAGES = 16;
/// Indexed rail jump window, keyed by seq bucket; neighbors warm after it so a fast drag finds pages.
const INDEXED_PAGE_RADIUS = 1000;
const INDEXED_PAGE_LIMIT = 2000;
const INDEXED_PAGE_CACHE_LIMIT = 8;
/// `fillIndexedGaps` pages per redraw; each refolds gap to tail, else pages × (gap + tail) folds.
const INDEXED_GAP_PAGES_PER_DRAW = 4;
/// Frames `fillIndexedGaps` waits: jump page commits, rail jumps, landing paints.
const INDEXED_GAP_FIRST_PAINTS = 3;

/// Prompt rows for turns between a fetched page and tail, in order, so the minimap holds size.
export function indexedPromptPlaceholders(
  index: PromptHeads,
  heldSeqs: ReadonlySet<number>,
  pageStart: number,
  tailStart: number,
): AcpmuxRow[] {
  const out: AcpmuxRow[] = [];
  // Bounded gap only, never the whole index.
  for (
    let at = PromptHeads.countBefore(index, pageStart + 1);
    at < index.length && PromptHeads.seq(index, at) < tailStart;
    at += 1
  ) {
    const seq = PromptHeads.seq(index, at);
    if (!heldSeqs.has(seq)) out.push({ ...PromptHeads.row(index, at), seq, kind: "user" });
  }
  return out;
}
/// Merges `placeholders` before the first row ordered after each (`OrderedRows.orderOf`);
/// O(rows + p log p), held rows keep order.
export function withPlaceholders(
  rows: readonly AcpmuxRow[],
  placeholders: readonly AcpmuxRow[],
  order: (row: AcpmuxRow) => number,
): AcpmuxRow[] {
  const pending = [...placeholders].sort((a, b) => (a.seq ?? Infinity) - (b.seq ?? Infinity));
  const out: AcpmuxRow[] = [];
  let next = 0;
  for (const row of rows) {
    const at = order(row);
    // ends: next advances until past this row or done
    while (next < pending.length && (pending[next]!.seq ?? Infinity) < at) out.push(pending[next++]!);
    out.push(row);
  }
  // ends: consumes a placeholder
  while (next < pending.length) out.push(pending[next++]!);
  return out;
}
/// `readSubagentLog` page cap.
const SUBAGENT_LOG_PAGES = 8;
/// Attach tries when the reply's session/machine no longer matches the row; then open fails.
const ATTACH_TRIES = 3;
/// `attachWatch`: the asked session/machine and each the row named since.
type AttachWatch = {
  sessionId: string;
  asked?: { createdAt: unknown; peer: unknown };
  seen: Map<string, { createdAt: unknown; peer: unknown }>;
  /// Newest queue summary during attach; the reply may predate it, so its empty detail can't clobber it.
  latestSummary?: { session: SessionSummary; seq?: number };
};

/// Permissions and handoff, asked with attach for one round trip (`startAttachReads`).
type AttachReads = { permissions: Promise<void>; handoff?: Promise<void> };
/// Sent attach and its reads; `dropped` via `dropEarly`, then `unsent` if awaiting the switch.
type SentAttach = {
  attaching: Promise<any>;
  reads?: AttachReads;
  hold?: boolean;
  dropped?: boolean;
  unsent?: boolean;
  /// `sendAttachAfterSwitch` answered.
  switched?: boolean;
  /// Missed guess (`guessHeld`): attach unsent if switch out.
  missed?: boolean;
};
/// `askEarly`'s guess sent with `initialize`: capabilities and origin; `guessHeld` re-asks on mismatch.
type HandshakeGuess = { capabilities: ReadonlySet<string>; local: boolean };
/// Guessed capabilities (capabilities.rs): settled (`settledAttachFailed` on refusal); hold only
/// once a host saw the switch on.
const GUESSED_SETTLED: ReadonlySet<string> = new Set([SETTLED_ATTACH_CAPABILITY]);
const GUESSED_HELD: ReadonlySet<string> = new Set([SETTLED_ATTACH_CAPABILITY, HOLD_ATTACH_CAPABILITY]);
/// Attach asked with the chat list (`askEarly`): first frame waits one reply after handshake.
/// `live` buffers records until taken, then applies them after any kept tail.
type EarlyAttach = {
  sessionId: string;
  generation: number;
  watch: AttachWatch;
  /// It asked the row store's switch before its attach (`sendAttachAfterSwitch`), as its guess said:
  /// `guessHeld` checks this against the handshake's answer, not the guess read a second time.
  switchAsked: boolean;
  sent: SentAttach;
  live: EventRecord[];
};

/// Reconnect attach for records after `afterSeq` only, not up to OPEN_PAGE_BYTES again
/// (cmuxterm-hq#14027). `laid`: taken as forward page (`attachWatched`), unset on fallback;
/// `hasMore`: more past it; `lastSeq`: log end at read.
type ForwardAttach = { afterSeq: number; laid?: boolean; hasMore?: boolean; lastSeq?: number };

/// Waits on settling only.
const ignore = () => undefined;

/// The attach reply's row, if `sessionId`'s here; a peer-forwarded one (`server/peer_forward.rs`)
/// names that peer at top level.
/// `_acpmux/resolve` card-only fields (hub/locate.rs `card`).
const CARD_ONLY = new Set(["host", "link", "beads", "matches"]);

/// Resolve card as a row if exactly `asked` (id, name, harness/qualified id); nulls dropped.
export function resolvedRow(reply: unknown, asked: string): Session | undefined {
  const card = (reply as { session?: unknown } | null | undefined)?.session as Record<string, unknown> | undefined;
  if (!card || typeof card !== "object" || typeof card.sessionId !== "string" || !card.sessionId) return undefined;
  const names = [card.sessionId, card.name, card.agentSessionId, card.qualifiedSessionId];
  if (!names.includes(asked)) return undefined;
  const row: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(card))
    if (value !== null && value !== undefined && !CARD_ONLY.has(key)) row[key] = value;
  return row as Session;
}

export function attachedLocalRow(result: unknown, sessionId: string): Session | undefined {
  const reply = result as { session?: unknown; peer?: unknown } | undefined;
  const row = reply?.session as Session | undefined;
  if (!row || typeof row !== "object" || row.sessionId !== sessionId) return undefined;
  return typeof row.peer === "string" || typeof reply?.peer === "string" ? undefined : row;
}

/// `settled-attach-v1` view: frame end and fork-able turn ends; undefined for plain/old replies.
export type SettledView = { lastSeq: number; forkSeqs: readonly number[] };

export function settledView(result: unknown): SettledView | undefined {
  const settled = (result as { settled?: unknown } | undefined)?.settled;
  if (!settled || typeof settled !== "object") return undefined;
  const view = settled as { lastSeq?: unknown; forkSeqs?: unknown };
  if (typeof view.lastSeq !== "number" || !Number.isFinite(view.lastSeq)) return undefined;
  const forkSeqs = Array.isArray(view.forkSeqs)
    ? view.forkSeqs.filter((seq): seq is number => typeof seq === "number" && Number.isFinite(seq))
    : [];
  return { lastSeq: view.lastSeq, forkSeqs };
}

/// Settled page records after `drawnThrough` (rows drawn before attach: kept tail, Mac copy,
/// reconnect); `heldThrough` = newest held seq (0 none). Undefined (caller `rebuild`s) on a gap,
/// nothing held, a live record past the rows (`takeEarly`, `apply`), or no settled view. Empty when
/// nothing new: refolding re-rendered the whole transcript before the first frame (settled page, Leo 2026-11-21).
export function settledAppend(
  page: readonly EventRecord[],
  drawnThrough: number,
  heldThrough: number,
  view: SettledView | undefined,
): EventRecord[] | undefined {
  if (!view || drawnThrough <= 0 || heldThrough <= 0 || heldThrough > drawnThrough || page.length === 0)
    return undefined;
  const oldest = Math.min(...page.map((event) => event.seq));
  if (oldest > drawnThrough + 1) return undefined;
  return page.filter((event) => event.seq > drawnThrough).sort((a, b) => a.seq - b.seq);
}

/// First page from its first turn opener on when older records exist; `backfillOpen` reads the
/// partial turn. Kept whole with no later opener or with `COMMANDS_KIND`.
export function firstTurnOnward(page: EventRecord[], hasMore: boolean): EventRecord[] {
  if (!hasMore || page.length < 2) return page;
  const sorted = [...page].sort((a, b) => a.seq - b.seq);
  const at = sorted.findIndex((event) => startsTurn(event));
  if (at <= 0) return page;
  if (sorted.slice(0, at).some((event) => event.kind === COMMANDS_KIND)) return page;
  return sorted.slice(at);
}

/// Whether an open's first page lies wholly after a turn that ended (cmux#68961): older records remain,
/// the chat is not running, and the page holds no turn start and no turn end. Records that come after
/// a turn's end (background tasks, subagent progress, a prompt suggestion) can fill FIRST_PAGE_BYTES
/// on their own; such a page drew under the turn's opener (`servedTurnOpener`) as a turn still running,
/// every thought and call in sight, and folded it under "Worked for" a moment later when the backfill
/// brought its end. The turn's end is read before the first paint instead (`wholeEndedTurn`).
export function pageAfterEndedTurn(page: readonly EventRecord[], hasMore: boolean, running: boolean): boolean {
  if (!hasMore || running || page.length === 0) return false;
  return !page.some((event) => startsTurn(event) || (event.dir === "mux" && TURN_END_KINDS.has(event.kind)));
}
const TURN_END_KINDS: ReadonlySet<string> = new Set(["turn_end", "turn_result", "turn_error"]);

/// Reply's opener of the turn the page starts in (`server/requests/turn_opener.rs`): undefined if
/// unsaid or rows predate the page (`fetchTurnOpener` then); null if none.
function servedTurnOpener(
  result: { turnOpener?: unknown } | undefined,
  page: EventRecord[],
  rows: EventRecord[],
  sessionId: string,
): EventRecord | null | undefined {
  if (!result || !("turnOpener" in result)) return undefined;
  const first = page[0];
  if (!first || rows[0]?.seq !== first.seq) return undefined;
  // Starts on an opener: the named one was the trimmed partial turn's.
  if (startsTurn(first)) return null;
  const opener = result.turnOpener as EventRecord | null | undefined;
  if (!opener || typeof opener !== "object" || typeof opener.seq !== "number") return null;
  if (opener.seq >= first.seq || !startsTurn(opener)) return null;
  return { ...opener, sessionId: opener.sessionId ?? sessionId };
}

/// Row named another session/machine since the ask (A→B→A too) or than `replyOf`.
function strayedFrom(watch: AttachWatch, replyOf?: unknown): boolean {
  const asked = watch.asked;
  return [...watch.seen.values()].some(
    (seen) =>
      seen.peer !== asked?.peer ||
      (typeof seen.createdAt === "number" &&
        ((typeof asked?.createdAt === "number" && seen.createdAt !== asked.createdAt) ||
          (typeof replyOf === "number" && seen.createdAt !== replyOf))),
  );
}
/// One bounded page per older read, shown on arrival so long turns never block (Leo
/// 2026-10-29: "I can't scroll up past the current turn after restarting").
/// `readOlderAhead` serves repeats; `readWindow` lands whole.
const OLDER_PAGES_PER_ASK = 1;
/// The most big pages (OLDER_PAGE_BYTES) an older ask reads to bring a cut turn whole (`fetchOlder`):
/// past it the turn draws a page at a time, as any other.
const CUT_TURN_PAGES = 8;
/// Older Claude Code turns: acpmux pages them before `native_history`'s `before`
/// (transcript byte offset; hub/native_history.rs).
const NATIVE_HISTORY_KIND = "native_history";
/// Max native pages one older read takes when they add no turn; each reads ≤16 MiB.
const NATIVE_PAGES_PER_ASK = 4;
/** Failed session list retry delay. */
const SESSION_REREAD_MS = 2000;
/// Peer reread while a chat's machine connects.
const MISSING_RECHECK_MS = 2000;

/// Chat's machine from its kept summary; no `peer` means unknown (peer_forward.rs omits it).
/// The machine a `HOST/NAME` tab id names, else undefined.
function namedMachine(id: string): string | undefined {
  const slash = id.indexOf("/");
  return slash > 0 && slash < id.length - 1 && !id.includes(" ") ? id.slice(0, slash) : undefined;
}

function keptPeer(sessionId: string): string | undefined {
  const peer = keptTail(sessionId)?.summary?.peer;
  return typeof peer === "string" && peer ? peer : undefined;
}

/// Each chat's slash commands from its last attach on this page (a few dozen chats): back on a
/// chat, `/` lists them at once instead of "No commands" until the attach (Leo 2026-10-19).
const knownCommands = new Map<string, SlashCommand[]>();
function rememberCommands(sessionId: string, commands: SlashCommand[]) {
  knownCommands.delete(sessionId);
  knownCommands.set(sessionId, commands);
  // ends: each pass deletes the oldest key, down to 32 (oldest out).
  while (knownCommands.size > 32) knownCommands.delete(knownCommands.keys().next().value!);
}
/// What a chat's last read left, so opening it again draws it on the frame the open lands instead
/// of after acpmux's attach round trip (Leo 2026-10-20: a chat "should be instant if cached"). The
/// attach still goes out and lays what acpmux holds now over it; an unchanged chat replays to the
/// same rows, so nothing moves (test/chat-open-perf.test.ts). The tails themselves live in
/// tailCache.ts, which also shares them with the next tab through the app host.
/// The longest a chat switch keeps the chat before on screen while the new one attaches. Match the
/// cold-open hold: a busy daemon must not expose a blank transcript between the old and new chats.
const SWITCH_HOLD_MS = 1_500;
/// Resets (`resetSessionState` causes) that read the chat on screen again, the same chat: its rows stay
/// up until the re-read draws (`rowsWhileRereading`), past the switch hold.
const REREAD_CAUSES: ReadonlySet<string> = new Set([
  "select",
  "peer back: read again",
  "window reconnect",
  "attach retried",
  "peer copy redrawn",
  "left the store",
]);
/// Left chats' row maps kept (`leftRows`); rows are held by tailCache.ts `KEPT_TAILS`.
const LEFT_ROWS_KEPT = 8;
/// Unshown recent chats kept folded ahead (`warmedRows`).
const WARMED_ROWS_KEPT = 4;

/// Chat folded while idle (`warmRows`): first-open rows, fold family, and model/harness identity.
export interface WarmedChat {
  sessionId: string;
  rows: readonly AcpmuxRow[];
  family: string | undefined;
  harness?: string;
  model?: string;
}
/// Max hold of a chat's offline copy (whole) while its machine's page and gap are read
/// (`reattachPeerCopy`; the page alone has a hole). Ends when both land or either fails.
const GAP_HOLD_MS = 30_000;
/// The widest hole between the records the pane holds and an attach's page that the open waits on
/// (one `_acpmux/events` read). A wider one (a long chat that ran on for hours while the pane was
/// away, or while its gap read kept failing) is read after the open, which the chat's connection
/// and its "Waiting for the agent service" line do not wait on; every hole is drawn once, when all
/// of it is in (`fetchMissedEvents`). Read forward and drawn read by read, the rows above the newest
/// turn were swapped for later and later stretches of the past while the open waited on all of
/// them, and the turn's Thinking clock and the subsession chip read the stretch being drawn (Leo,
/// 2026-11-17: "THIS KIND OF RERENDER RESHIFT RE-MOVING EVERYTHING IS UNACCEPTABLE").
export const BRIDGE_MAX_SEQS = 5_000;
/// ``AcpmuxDirectClient.readAhead``: the user, 2026-10-21, "switching between
/// different chiefs and messages/conversations needs instant loading of messages". Prefetch
/// recent chats when idle (test/chat-switch-prefetch.test.ts): count, parallel reads (one
/// read-only `_acpmux/events` page), start delay, staleness.
const READ_AHEAD_RECENT = 12;
const READ_AHEAD_LANES = 2;
const READ_AHEAD_DELAY_MS = 600;
const READ_AHEAD_REFRESH_MS = 5_000;
/// Max switch wait on an in-flight read-ahead (hover): about one local round trip.
const READ_AHEAD_WAIT_MS = 150;
/// Max last-snapshot hold on connect.
const OPEN_HOLD_MS = 1500;
/// Max age of the attach draft the composer's first read takes (`earlyDraft`); later re-ask.
const EARLY_DRAFT_FRESH_MS = 5_000;
/// Chat open/switch requests (watch, attach, detach, visibility, reads), one round trip each:
/// past CHAT_OPEN_PROGRESS_MS they count as waiting and the liveness probe runs, so a click
/// after an acpmux restart reconnects (Leo, ask-fdfc5d8abb: "I can't access any directly
/// clicking from my workspace ... it fixes itself"). Not session/prompt. Only a threshold
/// (`expectReply`): a daemon answering the probe keeps its requests.
const CHAT_OPEN_METHODS = new Set([
  "_acpmux/watch",
  "_acpmux/attach",
  "_acpmux/detach",
  "_acpmux/view",
  "_acpmux/events",
]);
const CHAT_OPEN_PROGRESS_MS = 10_000;
/// Chat whose kept tail drew then connect failed: retries redraw only once acpmux answers
/// (`drawTailWhileConnecting`). Cleared on connect.
let connectFailedAfterEarlyTail: string | undefined;
/// Task-result promptId prefix (hub/offers.rs).
const OFFER_RESULT_PROMPT = "offer-result-";
/// Self-started turn (backgroundTurns.ts).
const BACKGROUND_TURN_KIND = "background_turn";
/// acpmux's lost-card refusals (hub/secrets.rs).
/// Capability: tree-listed subagents (`_acpmux/subagents`).
const SUBAGENT_LIST_CAPABILITY = "subagent-list-v1";
/// `_acpmux/agent_login/*` capability ids.
const AGENT_LOGIN_CAPABILITIES = ["agent_login", "agent-login-v1"];
/// Remote wire only (RemoteAcpmuxWire): chatless login steps run on the chat's machine (cmux-tui
/// `agent-session-login-machine-v1`), never signing this Mac in from a Cloud card.
const AGENT_LOGIN_MACHINE_FEATURE = "agent_login_machine";
/// Memory inbox (`memory_offer`, `_acpmux/memory_resolve`); without it no card.
const MEMORY_INBOX_CAPABILITY = "memory-inbox-v1";
/// Remote (Cloud, SSH) machine opens side chats itself (`_acpmux/side_chat`).
const SIDE_CHAT_FEATURE = "side_chat";
/// `requestId` retries get the first fork (hub/fork_request.rs, #50084); old ones refuse.
const FORK_REQUEST_FEATURE = "forkRequestId";
const SECRET_GONE = ["no secret request with that id", "the agent stopped waiting"];
/// Forks a subagent's context (`subagentId`, hub/fork.rs); else no fork on its chips.
export const SUBAGENT_FORK_CAPABILITY = "acp.session.fork.subagent.v1";
/// Turn before/after page shots (`_acpmux/turn_shots`, hub/turn_shots.rs).
const TURN_SHOTS_CAPABILITY = "turn-shots-v1";
/// Holds prompts for a down machine (`_meta.acpmux.waitForLink`, `_acpmux/prompt_held`);
/// only its host passes the key.
const PROMPT_LINK_WAIT_CAPABILITY = "prompt-link-wait-v1";
/// Capability: wrap-up Try it on/Keep/Revert (`_acpmux/customize_run`).
const CUSTOMIZE_RUN_CAPABILITY = "customize-run-v1";

/// Forked subagent: `subagentName` or `forkOf.name`.
export function forkedSubagentName(msg: Record<string, unknown> | undefined): string | undefined {
  if (!msg) return undefined;
  const named = typeof msg.subagentName === "string" ? msg.subagentName.trim() : "";
  if (named) return named;
  const forkOf = msg.forkOf && typeof msg.forkOf === "object" ? (msg.forkOf as Record<string, unknown>) : undefined;
  const name = typeof forkOf?.name === "string" && forkOf.subagentId ? forkOf.name.trim() : "";
  return name || undefined;
}

/// Whether `name` names `session`: name, short name, or a remote `<peer>/<name>`'s bare name.
function namesChat(session: Session, name: string): boolean {
  const listed = session.name?.trim();
  return (
    listed === name || session.shortName?.trim() === name || (!!session.peer && listed === `${session.peer}/${name}`)
  );
}

/// The listed chat a non-session tab id names: its name, short name, or `agentSessionId`
/// (`acpmux ls --json`'s first column). `session`: the one match, opened and rebound.
/// `ambiguous`: several (chatUnavailable.ts `gone`). Neither: none (machine may be offline).
export function chatNamedBy(id: string, sessions: readonly Session[]): { session?: string; ambiguous: boolean } {
  if (!id || sessions.some((session) => session.sessionId === id)) return { ambiguous: false };
  const named = sessions.filter(
    (session) =>
      (typeof session.agentSessionId === "string" && session.agentSessionId === id) || namesChat(session, id),
  );
  if (named.length === 1) return { session: named[0]!.sessionId, ambiguous: false };
  return { ambiguous: named.length > 1 };
}

/// Hidden page's non-stream draw delay (`emitInFrame`).
const HIDDEN_DRAW_MS = 50;

/// Other chats' draw throttle: each walks App.tsx's whole list (12,000 chats on Leo's Mac).
const OTHER_CHATS_DRAW_MS = 500;
/// Other chats wait this long after a scroll.
const SCROLL_QUIET_MS = 150;
/// Cap: self-scrolling pages never rest.
const SCROLL_HOLD_MAX_MS = 2_000;

/// Last wheel/scroll time (monotonic), via one lazy passive capture listener per window.
const scrolledAt = new WeakMap<Window, number>();
function lastScrollAt(): number {
  if (typeof window === "undefined") return Number.NEGATIVE_INFINITY;
  const win = window;
  const at = scrolledAt.get(win);
  if (at !== undefined) return at;
  scrolledAt.set(win, Number.NEGATIVE_INFINITY);
  const note = () => scrolledAt.set(win, performance.now());
  for (const type of ["wheel", "scroll"]) win.addEventListener(type, note, { capture: true, passive: true });
  return Number.NEGATIVE_INFINITY;
}

/// Hidden pages' first-frame work (snapshot, prompt index); one visibility listener.
const waitingForShow = new Set<() => void>();
let stopWaitingForShow: (() => void) | undefined;
function waitForShow(wait: () => void): void {
  if (waitingForShow.size === 0 && typeof document !== "undefined") {
    stopWaitingForShow = onPageVisibilityChange(() => drawShown(), document);
  }
  waitingForShow.add(wait);
}
function stopWaiting(wait: () => void): void {
  if (waitingForShow.delete(wait) && waitingForShow.size === 0) {
    stopWaitingForShow?.();
    stopWaitingForShow = undefined;
  }
}
function drawShown(): void {
  if (!pageShown()) return;
  stopWaitingForShow?.();
  stopWaitingForShow = undefined;
  const due = [...waitingForShow];
  waitingForShow.clear();
  for (const wait of due) wait();
}

/// Runs `run` before the next frame, or after 50 ms if a shown page draws none (occluded).
/// Hidden pages wait until shown, then draw all that landed (`emitInFrame` holds one
/// snapshot). Waits share one listener; cancel works in any state. Frame and fallback
/// cancel each other, else idle wakeups after every frame (CMUX-571).
/// The first frame after a key draws the key alone: the stream's work waits one frame, once
/// (schedule/keyFrame.ts), so the composer's echo never waits behind the transcript's commit.
export const nextFrame = (run: () => void): (() => void) => {
  let done = false;
  let stopPending: (() => void) | undefined;
  let yielded = false;
  const frame = () => {
    if (done) return;
    if (!pageShown()) return waitForShow(frame);
    let ran = false;
    let drawn: unknown;
    let fallback: ReturnType<typeof setTimeout> | undefined;
    const stop = () => {
      if (typeof cancelAnimationFrame === "function" && typeof drawn === "number") cancelAnimationFrame(drawn);
      if (fallback !== undefined) clearTimeout(fallback);
      stopPending = undefined;
    };
    const once = (frameTime?: number) => {
      if (ran || done) return;
      if (!yielded && typeof frameTime === "number" && keyFrame(frameTime)) {
        yielded = true;
        drawn = requestAnimationFrame(once);
        return;
      }
      ran = true;
      stop();
      if (!pageShown()) return waitForShow(frame);
      done = true;
      run();
    };
    stopPending = stop;
    drawn = requestAnimationFrame(once);
    fallback = setTimeout(once, 50);
    // Instant frame: no fallback.
    if (ran) stop();
  };
  frame();
  return () => {
    done = true;
    stopPending?.();
    stopWaiting(frame);
  };
};

/** Non-visible work after a visible frame, never while hidden.
 * A task after rAF lets paint go first; close cancels.
 */
/// A read's promise and its one-shot settle (a second settle is a no-op).
function settler(): { read: Promise<boolean>; settle: (value: boolean) => void } {
  let finish!: (value: boolean) => void;
  const read = new Promise<boolean>((resolve) => {
    finish = resolve;
  });
  let settled = false;
  return {
    read,
    settle: (value) => {
      if (settled) return;
      settled = true;
      finish(value);
    },
  };
}

function afterPaint(run: () => void): () => void {
  let frame: number | undefined;
  let task: ReturnType<typeof setTimeout> | undefined;
  let done = false;
  const hidden = () => !pageShown();
  const stop = () => {
    done = true;
    if (frame !== undefined) cancelAnimationFrame(frame);
    if (task !== undefined) clearTimeout(task);
    stopWaiting(schedule);
  };
  const finish = () => {
    task = undefined;
    if (done) return;
    if (hidden()) return waitForShow(schedule);
    stop();
    run();
  };
  const schedule = () => {
    if (done || frame !== undefined || task !== undefined) return;
    if (hidden()) return waitForShow(schedule);
    if (typeof requestAnimationFrame === "undefined") {
      task = setTimeout(finish, 0);
      return;
    }
    frame = requestAnimationFrame(() => {
      frame = undefined;
      if (!done) task = setTimeout(finish, 0);
    });
  };
  schedule();
  return stop;
}

/// A counter keeps same-ms notices distinct.
let notices = 0;
const noticeId = (kind: string) => `${kind}-${(notices += 1)}`;

/// Drawn rows with their chat and proof.
type ShownRows = {
  sessionId: string | undefined;
  rows: readonly AcpmuxRow[];
  peer: string | undefined;
  generation: number | undefined;
};

/// acpmux's max (hub/processes.rs).
const PROCESS_LIST_PAGE = 1_000;
/// Page cap (100,000 processes) against endless cursors.
const PROCESS_LIST_MAX_PAGES = 100;

/// Whether the gap from `heldThrough` to `pageOldest` exceeds `BRIDGE_MAX_SEQS`.
export function bridgeTooWide(heldThrough: number, pageOldest: number): boolean {
  return heldThrough > 0 && pageOldest > heldThrough + 1 + BRIDGE_MAX_SEQS;
}

/// A lost connection's chat, for the next client (`carriedChat`, `connect`). Leo,
/// 2026-11-11: "it keeps showing and then hiding, and then showing and then hiding your
/// responses, or my responses". New `onLost` clients reread from nothing: rows flickered
/// and replies remounted under new ids. Now records, row ids and rows carry; the attach
/// merges (`open`'s `resumeAfter`), keeping shown rows' nodes.
export type CarriedChat = {
  sessionId: string;
  events: EventRecord[];
  rows: readonly AcpmuxRow[];
  generation: number | undefined;
  peer: string | undefined;
  summary: Record<string, any> | undefined;
  turnOpener: EventRecord | undefined;
  historyExhausted: boolean;
  queue: QueuedPrompt[];
  configSeq: number;
  usageFromSeq: number;
  promptRowKeys: ReadonlyMap<string, string>;
  optimisticPromptRows: ReadonlyMap<string, string>;
  optimisticPromptTexts: ReadonlyMap<string, string>;
  queueAuthors: ReadonlyMap<string, Participant | null>;
  /// Resume after `lastSeq`; older pages from `firstSeq`.
  lastSeq: number;
  firstSeq: number | undefined;
  /// Unfilled gap-read holes (`gapReads`); the next open resumes from the lowest.
  gapSeqs: number[];
  /// Next older native page's end (`nativeNext`).
  nativeNext: { before: number; mark?: string } | undefined;
};

/** Direct browser client for the authenticated acpmux WebSocket protocol. */
/// Every native root a session summary names into `fold`: the chat's current agent session and
/// the earlier ones acpmux retired (`retiredAgentSessionIds`), which older records still name.
/// True when a record already folded named one of them: the rows drawn from it are stale.
function seedRoots(
  fold: SubagentFold,
  summary: { agentSessionId?: unknown; retiredAgentSessionIds?: unknown } | undefined,
): boolean {
  const retired = summary?.retiredAgentSessionIds;
  let named = false;
  if (Array.isArray(retired)) for (const id of retired) named = fold.setRoot(text(id)) || named;
  return fold.setRoot(text(summary?.agentSessionId)) || named;
}

/// A paged read that said more yet held nothing new fails like a lost read: the hole is kept
/// for a retry (an offline copy stays).
class StalledReadError extends Error {
  readonly reason = "read_stalled";
}

/// If input shows the task repeated the command, only an authored description stays prose.
function backgroundCallLabel(tool: AcpmuxActivity["tool"], command?: string, fallback?: string): string | undefined {
  if (!tool || tool.command || !command || tool.description !== command.trim()) return tool?.description || fallback;
  return (tool.inputSummary && callDescription(parseJsonObjectFrame(tool.inputSummary))) || fallback;
}

export class AcpmuxDirectClient {
  // Quiet alone never ends a socket. A request waiting this long triggers one cheap
  // `probeDaemon`; any daemon answer, even an error, keeps the socket. Timed from the request:
  // the bridge answers some frames itself (`_acpmux/status`, refusals).
  private static readonly DAEMON_PROBE_AFTER_MS = 5_000;
  // No frame this long after the probe: acpmux restarted under the bridge; re-handshake
  // (ask-34b8c4ef25). Below the 25 s failure deadline.
  private static readonly DAEMON_PROBE_ANSWER_MS = 15_000;
  // Probe-less wires (`RemoteAcpmuxWire`: `_acpmux/peers` is `remote.unsupported`) drop the
  // socket only after this much silence.
  private static readonly DAEMON_LIVENESS_GRACE_MS = 120_000;
  // A live daemon can still lose a request (dropped frame or reply). This often, the page asks
  // what it still runs (`checkRequests`, `server/in_flight.rs`); one read but neither run nor
  // answered twice is lost, so the socket drops and the prompt journal recovers it.
  private static readonly REQUEST_CHECK_MS = 10_000;
  private static readonly REQUEST_LOST_CHECKS = 2;
  // Answered; reply trails the turn's events.
  private static readonly REQUEST_ANSWERED_CHECKS = 3;
  /// Coalesces each frame's event snapshots; set by main.tsx (``nextFrame``), unset snapshots
  /// per event.
  static scheduleFrame: ((run: () => void) => (() => void) | void) | undefined;
  /// Commits a frame's snapshot before that frame paints (frameCommit.ts `commitInFrame`); unset, the
  /// renderer commits a task after the frame.
  static commitInFrame: ((draw: () => void) => void) | undefined;
  /// Queued snapshot's state.
  private frameSnapshot?: string;
  /// Another chat changed while hidden.
  private listChangedWhileHidden = false;
  /// Hidden page paused its list watch; showing catches up from the frozen cursor.
  private listPausedWhileHidden = false;
  /// Newest snapshot reason while hidden; one snapshot publishes on show.
  private hiddenEmit?: string;
  /// Last `isWorking`, tracked hidden too.
  private drawnWorking = false;
  private drawnWorkingSession?: string;
  /// Last event only grew streaming text.
  private streamGrew = false;
  /// Shown chat's ended turns.
  private turnsEnded = 0;
  private hiddenDraw?: ReturnType<typeof setTimeout>;
  /// Pending other-chat draw, last draw time.
  private otherChatsDraw?: ReturnType<typeof setTimeout>;
  private otherChatsDrawnAt = Number.NEGATIVE_INFINITY;
  /// When pending began.
  private otherChatsSince?: number;
  /// Last snapshot's list; live reader between (otherChatsLive.ts).
  private drawnSessions?: readonly AcpmuxSessionEntry[];
  private otherChatsLive?: (sessions: readonly AcpmuxSessionEntry[]) => boolean;
  /// Pending frame; one, cancelled on close.
  private frameRequest?: { cancel?: () => void };
  private socket?: WebSocket;
  private browserIdentity?: BrowserDeviceIdentity;
  private browserDeviceReady = false;
  /// The browser sign-in gate's subscription (browserDevice.ts): a new sign-in reconnects now, a sign-out drops the socket.
  private browserSignInWatch?: () => void;
  private nextRequest = 1;
  private pending = new Map<
    number | string,
    {
      resolve: (value: any) => void;
      reject: (error: Error) => void;
      timer?: ReturnType<typeof setTimeout>;
      waiting?: boolean;
      retryable: boolean;
      /// Resends (busy retry).
      send: () => void;
      /// Busy refusals it has had.
      busy: number;
      /// First sent; probe timed from oldest.
      since: number;
      /// `_acpmux/status` replies prove no daemon.
      method: string;
      /// Last sent; unset awaiting a slot.
      sentAt?: number;
    }
  >();
  /// Since when the daemon owes life (unanswered probe, or probe-less wire past threshold):
  /// shows "Waiting for the agent service", never for a merely slow daemon (Leo, 2026-11-19:
  /// the GUI too coupled to load, size and history). UI state, not failure.
  private daemonWaitingSince?: number;
  /// Waiting pending requests (`markWaiting`, `noteRequestSettled`): no per-reply walk (N²).
  private waitingRequests = 0;
  private daemonLastFrameAt = Date.now();
  /// In-flight liveness probe; unset if nothing waits or it was answered.
  private daemonProbe?: { at: number; id: number };
  /// Last daemon proof: open or probe answer.
  private daemonProvedAt = Date.now();
  /// Last daemon-only frame (notification, non-bridge result): alive if slow. Host error frames
  /// and `_acpmux/status` don't count.
  private daemonFrameAt = 0;
  /// Probe refused: `DAEMON_LIVENESS_GRACE_MS`.
  private daemonProbeRefused = false;
  private daemonLivenessTimer?: ReturnType<typeof setTimeout>;
  /// Out `_acpmux/request_state` (`checkRequests`); asks requests ≥`REQUEST_CHECK_MS` old.
  private requestCheck?: { id: number; at: number; asked: Set<number | string> };
  /// Daemon's last answer to it.
  private requestCheckedAt = 0;
  /// Host/daemon can't answer (old/remote).
  private requestCheckOff = false;
  private requestCheckTimer?: ReturnType<typeof setTimeout>;
  /// Checks in a row daemon didn't run it.
  private requestStrikes = new Map<number | string, number>();
  /// Daemon's request budget (requestBudget.ts), per connection.
  private budget = new RequestBudget();
  private events: EventRecord[] = [];
  private rows = new OrderedRows();
  /// Left chats' drawn rows (`rememberCurrentTail`), newest last, ≤ ``LEFT_ROWS_KEPT``. Reopened,
  /// unchanged rows reuse these (`OrderedRows.keepSame`): no row-keyed rebuild (settled-page bench, chat_switch).
  private readonly leftRows = new Map<string, ReadonlyMap<string, AcpmuxRow>>();
  /// Left rows for `drawKeptTail`'s rebuild only.
  private revisitRows: ReadonlyMap<string, AcpmuxRow> | undefined;
  /// Never-shown kept-tail chats folded while idle (`warmRows`), ≤ ``WARMED_ROWS_KEPT``, newest
  /// last; first open reuses them like `leftRows`, with pre-shaped turns (chat_switch bench).
  private readonly warmedRows = new Map<string, ReadonlyMap<string, AcpmuxRow>>();
  /// Tail each chat last folded from, so `nextToWarm` folds once (evicted ones refolded each idle
  /// slot: 2.4 of 6.5 ms/key).
  private readonly warmedTails = new Map<string, KeptTail>();
  /// For `onWarmed` to shape ahead.
  private readonly warmListeners = new Set<(warmed: WarmedChat) => void>();
  private warmIdle?: () => void;
  /// Offer id → row (SuggestedTasks.tsx).
  private offerRows = new Map<string, string>();
  /// Offers already prompted: replayed `queued` draws no 2nd line.
  private receivedOffers = new Set<string>();
  /// Offer-spawned chats, watched for subtitles.
  private readonly offerChildren = new OfferChildren(
    (method, params) => this.request(method, params, 15000),
    () => this.selectedSessionId,
    (child) => this.childChanged(child),
  );
  private sessions: Session[] = [];
  private browserWorkspaces?: BrowserWorkspaces;
  private workspaceRead = 0;
  /// Unlisted addressed-prompt senders.
  private unknownSenders = new Set<string>();
  /// Waiting prompts' authors from `queued`/`queue_updated`; acpmux omits them (mergeQueue).
  private queueAuthors = new Map<string, Participant | null>();
  /// Edited queued prompts (`queue_updated`): person's words, not acpmux's (mergeQueue).
  private queueEdited = new Set<string>();
  /// Newest page opens the chat and is followed (cx-2lv1k); later pages only for `readAllSessions`.
  /// Shared with the next client (`SessionPager.share`): a reconnect reads changes.
  private readonly sessionPages = new SessionPager<Session>(
    (method, params) => this.request(method, params),
    () => this.sessions,
    () => this.readPeerRows(),
  );
  /// `readAllSessions` read (ends early on a newer list); `laterAgain`: rerun it then.
  private laterRead?: Promise<void>;
  private laterAgain = false;
  /// Stops listening for `wantAllSessions`.
  private stopWantAll?: () => void;
  private sessionReread: ReturnType<typeof setTimeout> | undefined;
  /// Pending `readPeerRows` timer.
  private peerRowsRead: ReturnType<typeof setTimeout> | undefined;
  /// After watch lag: also resync Needs you asks.
  private sessionRereadResyncsAsks = false;
  /// By session object: unchanged sessions keep entries, skip render.
  private sessionEntries = new WeakMap<Session, AcpmuxSessionEntry>();
  /// Entries for their source list: an unchanged list (token, row change) gives the pane the same
  /// array, so nothing redraws.
  private sessionEntriesOf?: { sessions: Session[]; entries: AcpmuxSessionEntry[] };
  /// Same-id swaps (`sessionChanged`) `from`→`to`; `sessionEntryList` patches only `at`.
  private sessionsReplaced?: { from: Session[]; to: Session[]; at: number[] };
  /// Kept while numbers match (sameUsageStats).
  private summaryUsage?: SessionUsageStats;
  /// Kept while the row matches (autoSessionOf).
  private publishedAuto?: AutoSession;
  private publishedSummaryOf?: {
    summary: unknown;
    usage: unknown;
    start: AcpmuxSessionStart | undefined;
    value: AcpmuxSnapshot["summary"];
  };
  /// Auto start's scale-up warning: from `_acpmux/admission_waiting` (no `sessionId`) until attach.
  private startupAdmission?: AcpmuxSnapshot["startupAdmission"];
  /// Sole hearer of `_acpmux/admission_waiting`.
  private admissionWait?: { generation: number };
  /// The usage read in flight (refreshUsage).
  private usageRead?: Promise<void>;
  private selectedSessionId?: string;
  /** Linked session daemon lacks. */
  private missingSession?: string;
  private openRefusal?: ChatOpenRefusal;
  /// Unlisted-since and summary's machine, for chatUnavailable.ts.
  private missingSince = 0;
  private missingPeer?: string;
  /// Peer reread while machine connects.
  private missingRecheck?: ReturnType<typeof setTimeout>;
  /** Daemon lacked it at open, or it left while shown. */
  private missingReason?: MissingSessionReason;
  /// Several chats go by `missingSession` (`chatNamedBy`): say gone, don't wait.
  private missingAmbiguous = false;
  /// `_acpmux/resolve` answer for unmatched tab id `asked` (`resolveMissing`).
  private missingResolved?: { asked: string; session?: string; done: boolean };
  /// `missingPeer` from tab id `HOST/NAME`.
  private missingPeerNamed = false;
  /** Adopt refused as live elsewhere. */
  private liveAdopt?: { adopt: AcpmuxAdopt; canFork: boolean; command?: string };
  /** Take Over refused: app still runs it. */
  private liveTakeOver?: { canFork: boolean; command?: string };
  /// Only this chat shows the choice.
  private liveTakeOverFor?: string;
  private summary: Record<string, any> | undefined;
  /// Seq the config options are current at (attach `lastSeq`, then newer updates); older replays
  /// never revert them (Low→High).
  private configSeq = 0;
  /// `subsessionLimits` seq (attach `lastSeq`, newer `limits`); older replays don't revert.
  private limitsSeq = 0;
  /// `usageLimits` seq (attach `lastSeq`, newer `usage_limits`); older replays don't revert.
  private usageLimitsSeq = 0;
  /// Bumped when limits change other than via a `_acpmux/subsession/limits` reply; a reply that
  /// finds it moved is stale. Seq alone fails: re-attach can reuse `lastSeq`.
  private limitsVersion = 0;
  /// Serialized limit changes, each from the last.
  private limitsChain: Promise<unknown> = Promise.resolve();
  /// Goal current through attach lastSeq; older session-info can't replace it.
  private goalSeq = 0;
  private queue: QueuedPrompt[] = [];
  /// Withdrawn prompts, last QUEUE_WITHDRAWN_KEPT.
  private queueWithdrawn: readonly string[] = [];
  private pendingPermission?: AcpmuxPermission;
  /// Asks queued behind `pendingPermission` by id, oldest first; the card answers one at a time.
  private waitingPermissions = new Map<string, AcpmuxPermission>();
  private pendingSecret?: AcpmuxSecretAsk;
  private groupedPermissions = new Map<string, AcpmuxPermission>();
  /// Needs you asks (needsYou/asks.ts); relay trims `_acpmux/info` to `liveTree`, so host reads them.
  private readonly asks = new AskTracker(
    pendingReader(
      // Lazy: set before `gitRoute`. `fed`: read→undefined, tracker keeps state.
      () => this.gitRoute === "native",
      () => this.fedMode,
      (op, params) => postNative(op, params),
      (method, params) => this.request(method, params),
    ),
    permissionFromMessage,
    () => this.emitInFrame("asks"),
  );
  /// Last session list compared.
  private askedSessions?: readonly Session[];
  /// Open permission questions and edits held on one (cx-p5fgx) from ask/arrival till done.
  private openQuestions = new Set<string>();
  private heldEdits = new Set<string>();
  /// Undecided questions; a decision draws `questionRecord` (question/record.ts).
  private askedQuestions = new Map<string, AgentQuestion>();
  /// Prompted while asked (`answeredInChat`).
  private repliedWhileAsked = new Set<string>();
  /// Last declined/cancelled, to next prompt.
  private lastUnanswered?: { rowId: string; at: number };
  /// Open permission cards; answers draw permissions/record.ts receipts.
  private askedPermissions = new Map<string, AcpmuxPermission>();
  private commands: SlashCommand[] = [];
  /// Newest valid suggestion (`SUGGESTION_KIND`). Records older than `suggestionSeq` (newest set/
  /// clear) or `suggestionFence` (newest prompt/turn start) are history.
  private promptSuggestion: { text: string; seq: number } | undefined;
  /// `takeSuggestion` ran; the next send says so.
  private suggestionTaken = false;
  private suggestionSeq = 0;
  private suggestionFence = 0;
  private usage: { used: number; size: number; setup?: number; cacheExpiresAt?: number } | undefined;
  /// Running turn's output tokens since `turn_started` (WorkingFor.tsx); unset outside a turn or
  /// if its start was missed.
  private turnTokens: number | undefined;
  /// Output vs read split while every call named both (claude_stdio/inbound.rs); unset once one didn't.
  private turnTokenSplit: TurnTokenSplit | undefined;
  /// First seq with usage (attach page's first record if older exist, else 0); turns before it
  /// stay unset. Infinity until attach replies: early live events aren't whole turns.
  private usageFromSeq = Infinity;
  /// Applied update beats older fetched lists.
  private commandsApplied = false;
  private optimisticPromptRows = new Map<string, string>();
  /// Accepted prompts keep their row id across replay, never a new `user-${seq}`.
  private promptRowKeys = new Map<string, string>();
  /// Held prompt rows during `foldOlder`, so its page's `sender_claim` reaches drawn rows.
  private heldPromptRowKeys: Map<string, string> | undefined;
  private optimisticPromptTexts = new Map<string, string>();
  /// Our prompts in acpmux's queue: bubble hidden, back (failed, Retry) if refused later.
  private queuedSends = new Set<string>();
  /// `steerOnStart` steers: bubble stays, no queued row (Leo, 2026-11-24: "my message
  /// passes through the composer hat/composer area and it looks like it goes through the queue and
  /// THEN goes properly"). `queue_paused`: queued row.
  private steersOnStart = new Map<string, EventRecord>();
  private startSteerPromptIds = new Set<string>();
  /// Unread steers by row (streaming reply stays above; next message = read).
  private waitingSteers: readonly { rowId: string; promptId?: string }[] = [];
  /// Snapshot rows of `waitingSteers`, memoized.
  private waitingSteerRows: { from: readonly { rowId: string }[]; rows: readonly string[] } | undefined;
  /// Sent-now prompt, agent can't steer (`queue_order` `next`): turn ends (acpmux #22808) as
  /// `continued`, not Stop; prompt draws inside it.
  private interrupting?: string;
  /// Sent-now prompts that ended their turn → its summary row.
  private continuations = new Map<string, string>();
  /// Unrun sent-now prompt; if dropped the turn reads ended again (``dropContinuation``).
  private awaiting?: string;
  /// Ended turns; a summary still running one is ``staleRun``.
  private endedTurns = new Set<string>();
  /// Turns opened over: their ends are late.
  private supersededTurns = new Set<string>();
  /// Forced Stop retires compaction; next prompt fences its boundary. Unscoped later boundaries
  /// settle only on the turn's result.
  private retiredCompactionTurnId?: string;
  private retiredCompactionSeq?: number;
  private compactionFenceSeq?: number;
  /// Steer rows by promptId; a steer rerun as the next prompt (same id) is replaced by its row.
  private steerRows = new Map<string, string>();
  /// `stopping` turn (hub/cancel.rs) until it ends.
  private stoppingTurn?: { turnId?: string };
  /// Steers after `stopping`: never read. If stopped, they go below the stop (`deferLateSteers`);
  /// acpmux resends each (`steerRows`).
  private lateSteers: string[] = [];
  /// Drawn promptIds (kept across folds): an older page's re-run steer draws nothing.
  private promptsShown = new Set<string>();
  /// `sender_claim` by prompt id (sentFromHarness.ts): later rows read it; a late claim (kept
  /// prompts, older pages) updates the row.
  private sentFromPrompts = new Map<string, SentFrom>();
  /// Inbox notice row per prompt id (agentInbox), for late claims.
  private inboxClaimRows = new Map<string, string>();
  /// Until user-message gives a row id.
  private optimisticPromptAttachments = new Map<string, ComposerAttachment[]>();
  /// For retrying completed turns.
  private retryAttachments = new Map<string, ComposerAttachment[]>();
  private optimisticPromptParts = new Map<string, PromptContentPart[]>();
  private optimisticPromptInputs = new Map<string, string>();
  private retryInputs = new Map<string, string>();
  /// Resolved once acpmux takes it (echo or reply); refusal precedes, composer keeps it.
  private promptAccepts = new Map<string, (accepted?: { steer?: unknown; state?: unknown }) => void>();
  /// `_acpmux/prompt_held` (machine down/resuming): send waits "sending when ready", goes on
  /// link back (prompt-link-wait-v1).
  private promptHolds = new Map<string, () => void>();
  /// `_cmux/prompt_resend` notices (`AgentPanePromptRelay`) for `awaitResent`.
  private promptResends = new Map<string, (notice: PromptResendNotice) => void>();
  /// Ours: refusal answers the request (Retry bubble), no notice (``noticeRefusal``).
  private readonly sentPrompts = new Set<string>();
  /// Each prompt id acpmux took in the shown chat: the pane retires resent lost prompts
  /// (lostPrompt.ts).
  promptShown?: (promptId: string) => void;
  private sawPrompt(event: EventRecord): void {
    if (!this.promptShown || (event.kind !== "user_message" && event.kind !== "queued")) return;
    const promptId = event.msg?.promptId;
    if (typeof promptId === "string") this.promptShown(promptId);
  }
  private sawPrompts(events: readonly EventRecord[]): void {
    if (this.promptShown) for (const event of events) this.sawPrompt(event);
  }
  /// Retry's input, by row.
  private failedPrompts = new Map<string, { input: string; attachments: ComposerAttachment[]; promptId?: string }>();
  /// Re-asked at dispatch after uploads (state may change): why not now (`@computer-use` not ready,
  /// CMUX-682). Held, it returns like a refusal.
  sendHold?: (text: string) => string | undefined;
  /// Host's unsent store (unsentPrompts.ts), our entries by promptId. Only take, Remove or Edit
  /// clear one; relaunch redraws Not sent.
  private unsentStore?: UnsentPromptStore;
  private unsentKept = new Map<string, { sessionId: string; record: UnsentPromptRecord }>();
  /// Not sent rows from the store; `drawLostPrompt` may draw the same one.
  private restoredUnsent = new Set<string>();
  /// First store read done; only its prompts wait on `awaitHostResend`.
  private unsentRestoredOnce = false;
  /// Failed rows cleared by switch: Trust replay (failedRowTrustRetry.ts) resends
  /// on return (``restoreFailedPrompts``). Bounded ids.
  private clearedBySwitch = new Set<string>();
  /// Sends acpmux hasn't taken; only here.
  private untakenSends = 0;
  /// Retry refusals: "Still not sent".
  private retriedPrompts = new Set<string>();
  /// "Not sent" lines a refused held send left in the transcript (`heldSendNotice`): the next send
  /// acpmux takes clears them (Leo, 2026-11-30: "and this doesnt disappear").
  private sendFailureNotices = new Set<string>();
  /// ``resendItself`` prompts by row: next delay and timer.
  private selfResends = new Map<string, { delay: number; timer?: ReturnType<typeof setTimeout> }>();
  /// Each sent prompt's progress and row.
  private deliveries = new Map<
    string,
    { delivery: PromptDelivery; rowId: string; timers: ReturnType<typeof setTimeout>[] }
  >();
  private firstSeq?: number;
  /// Indexed rail-jump pages, keyed by generation (no cross-journal reuse); promises coalesce
  /// click and scrub.
  private indexedPages = new Map<string, Promise<EventRecord[]>>();
  /// Older pages that cannot change, kept across switches (`direct/sealedPages.ts`).
  private sealedPages = new SealedPages();
  /// Index-named prompts missing from a sparse page: hold rail geometry until real rows land.
  private indexedPlaceholders = new Map<string, AcpmuxRow>();
  /// Gaps below an indexed page (`mergeIndexedPage`), newest first, filled a page at a time
  /// (`fillIndexedGaps`) so turns draw whole.
  private indexedGaps: { after: number; before: number }[] = [];
  private indexedGapFill?: Promise<void>;
  /// Turn opener older than all held events: a Chief subagent's 100+ KB first prompt starts the
  /// page mid-turn (Lawrence 2026-10-19). Drawn first, not history; yields once a page brings it.
  private turnOpener?: EventRecord;
  /// Open turn's root prompt (`P~resume-n`→`P`, hub/auto_resume.rs), scoping a kept Stop (stopThroughReconnect.ts).
  private turnPrompt?: string;
  /// The open turn's prompt is a `/compact` (`compactTurnRunning`).
  private turnCompacts = false;
  private lastSeq = 0;
  /// Newest held surge (conversation/surgeHold.ts), drawn by session-info/agentSide.ts; survives refold.
  private surge?: SurgeHold;
  /// Gap reads out or failed (`fetchMissedEvents`): seq records are whole through. Resume and kept
  /// copies continue from the lowest, not `lastSeq`. One per read, so concurrent reads (lag,
  /// reconnect) never clear each other's hole.
  private readonly gapReads = new Map<number, { sessionId: string; seq: number }>();
  /// Lag during attach, for `resyncAfterLag`.
  private lagOwed?: { sessionId: string; generation: number };
  /// Rewinds seen (`noteRewind`); a read drops its answer if this moved, since a pre-rewind
  /// answer holds lost records (`readRewoundTail`).
  private rewindEpoch = 0;
  /// Last rewind (`noteRewind`): an attach out meanwhile repairs from it.
  private lastRewind?: { sessionId: string; generation: number; end: number; epoch: number };
  /// `_acpmux/rewound` held while the attach was out (`journalRewound`); applied on its reply.
  private rewindOwed?: { sessionId: string; generation: number; end: number };
  /// Seq whole through at the host's hide marker (AcpmuxPaneSocket+Hidden.swift); turn boundaries
  /// skip `lastSeq` past the hole; `host_hidden` resync starts here.
  private hiddenHole?: { sessionId: string; generation: number; afterSeq: number };
  /// Seq whole through when acpmux was told this page is hidden (`_acpmux/view {visible: false}`,
  /// `quietHidden`): acpmux omits `session/update` while turn boundaries still advance `lastSeq`,
  /// so `this.events` may hold a hole after `afterSeq` until `_acpmux/view {visible: true}` answers.
  private quietHiddenHole?: { sessionId: string; generation: number; afterSeq: number };
  private hostHidden = false;
  /// Failed `readMissedAfterLag`, socket open.
  private lagReadOwed?: { sessionId: string; generation: number; afterSeq: number };
  /// `readMissedAfterLag` out or retrying; `again`: oldest lag cursor since.
  private lagRead?: { sessionId: string; generation: number; again?: number; at: number };
  private gapReadKeys = 0;
  private turnOpen = false;
  /// Kept tail's turn acpmux lists ended: drawn ended (`endKeptTurn`) until a record
  /// reopens it (`reopenKeptTurn`) to end in place.
  private keptTurnEnd?: { id: string; turnId?: string; startedAt?: number; promptAt?: number };
  /// The pane's fold saw its last turn end (`turn_end`, `turn_result`, or acpmux holding none,
  /// ``hostEndedTurn``) and no turn start since. It is the one "turn ended" signal every end path
  /// sets: a summary that still says "running" without naming a turn the pane has not seen end is
  /// from before that end (``staleRun``), so the live line and its Thinking clock go with the end,
  /// not with acpmux's later status change (Leo, 2026-11-21: "the thinking timer is overstaying its
  /// welome after you just replied!").
  private turnEndSeen = false;
  /// Open turn's start (`turn_started` or `turn.startedAt`): the clock's origin, not a resumed
  /// old prompt. Unset: prompt time (turns.ts).
  private turnStartedAtMs?: number;
  /// Latest daemon timestamp acpmux heard the model answer in the running turn (`turn_alive` with
  /// `progress: "modelAnswered"` or `turn_heard`): keeps the live line out of a false wait when
  /// acpmux dropped the update (`todo_tools.rs` `plan` / `update_steps`).
  private turnModelHeardAtMs?: number;
  /// Local time a summary last said `starting` (``promptAwaitsStart``).
  private wakeSeenAt?: number;
  private promptStartTimer?: ReturnType<typeof setTimeout>;
  /// Prompt time; earlier starts are older (`dateTurnFromHost`).
  private turnPromptAtMs?: number;
  private autoResumedAttempt: number | undefined;
  /// Last prompt was a pre-expiry cache compaction (conversation/cacheCompaction.ts).
  private cacheCompactPrompt = false;
  /// Seq at Stop: only later turn events answer it, not replays (loadOlder, resync).
  private stopAfterSeq?: number;
  /// Stop's turn; only its result settles it.
  private stopTurnId?: string;
  /// Another turn opened after a bound Stop; only its own result still answers it.
  private stopSuperseded = false;
  /// Opener seen (`stopSeesTurnOpen`).
  private stopOpenerSeen = false;
  /// Live records' daemon turn id.
  private runningTurnId?: string;
  /// Seq at Stop; shows `stopping` till its turn ends or another opens (cf. `stopAfterSeq`).
  private stoppingAfterSeq?: number;
  /// Stop before its turn opened: `"pending"`, then the opener's seq, so a replay still
  /// counts it the stopped turn's.
  private stoppedTurnOpener?: "pending" | number;
  /// Tells a late opener from a new turn.
  private stoppedTurnId?: string;
  /// Fork's `forked` seq (cx-ncc.61).
  private forkedAtSeq: number | undefined;
  /// Model/route changes (`insertRunChange`).
  private runChanges: RunChange[] = [];
  /// Newest init line: what runs now, for Session Info and /status; `runChanges` keeps run starts.
  private latestStart?: { seq: number; start: AcpmuxSessionStart };
  /// The ids of the transcript lines `drawRunChanges` drew.
  private runChangeRows = new Set<string>();
  /// Replay fold limit (replay/ReplayScreen.tsx).
  private replayThrough?: number;
  /// `events` sorted by seq for `replay`, so a forward seek starts after the last shown.
  private replaySorted?: readonly EventRecord[];
  /// A `fed` client its page let go of (`dispose`).
  private disposed = false;
  /// Local minus session clock (SSH/Cloud peers stamp their own): min live arrival lag.
  private clockOffset?: number;
  /// Serves `acp.session.fork`.
  private canFork = false;
  private handoffSupported = false;
  private readonly peerEvents = new PeerStateEvents();
  /// `_meta.acpmux.extensions` methods.
  private extensions: readonly string[] = [];
  private features = new Set<string>();
  /// `_meta.acpmux.origin: "local"`; else WebSocket is remote, never pooled.
  private localOrigin = false;
  /// Origin acpmux names, else `unknown`.
  private origin: NonNullable<AcpmuxSnapshot["origin"]> = "pending";
  /// On the person's own Cloud machine.
  private ownerCloud = false;
  /// First list page read.
  private listedSessions = false;
  /// Drew a kept tail pre-attach (`drawKeptTail`); first paint shows it unfaded
  /// (tailCache.ts, AgentPaneView+Loading.swift).
  private drewKeptTail = false;
  private keptStoreTurn?: string;
  /// Attach's `settled-attach-v1` view for its chat/selection, drawn first; host told on paint
  /// (App.tsx `pane.painted`).
  private settled?: SettledView & { sessionId: string; generation: number };
  /// Tail drawn while connecting (`drawTailWhileConnecting`): chat, selection, newest seq. The
  /// attach lays its page over it; `resetSessionState` clears it.
  private earlyTail?: { sessionId: string; generation: number; through: number };
  /// Selection a connecting open may draw a tail for, until its draw.
  private earlyTailWindow?: number;
  /// `OPEN_HOLD_MS` hold; a tail drawn ends it.
  private openHold?: number;
  /// Drawn from the Mac's copy (peerCopy.ts) until attach; `offline` while unreachable.
  private peerCopy?: PeerCopy;
  /// Live records during an attach over kept-tail or copy rows. Ones above the rows apply live; if
  /// the attach disowns the rows (recreated, older log), only these join its page (`attach`).
  /// One per seq.
  private copyLive?: Map<number, EventRecord>;
  /// Machine back mid copy attach/read: read it after (`reattachIfBack`).
  private copyBack?: string;
  /// `drawPeerCopy`'s read out; `changed`: row changed meanwhile, so a read of another session
  /// reruns. One per read.
  private peerCopyReading?: { sessionId: string; changed: boolean };
  /// `createdAt` of on-screen rows (tail or attach); another session's copy resets it.
  private rowsGeneration?: number;
  /// Machine of on-screen rows, if known.
  private rowsPeer?: string;
  /// Superseded attaches fail without dropping the copy.
  private copyAttaches = 0;
  /// Last snapshot's chat and rows, with their proven machine and `createdAt`.
  private drawn?: ShownRows;
  /// Chat held at disconnect (`takeCarried`).
  private carried?: CarriedChat;
  /// Reset rows until next frame keeps or replaces them (`noteReplace`); `landings`: the attach
  /// landings counted at the reset (`rowsWhileRereading`).
  private cleared?: ShownRows & { cause: string; landings: number };
  /// Attaches that landed on this client, so a re-read knows whether its answer is in.
  private attachLandings = 0;
  /// The keys rows read again from another source keep (rows/keptKeys.ts), and whether the last frame's
  /// rows came from the row store.
  private readonly keptKeys = new KeptRowKeys();
  private drawnFromStore = false;
  /// Delisted tab chat's tail (`select`).
  private leftTail?: { sessionId: string; tail: KeptTail };
  /// Rows shown at reset (`shownRowsToKeep`): a same-chat resync reuses unchanged row objects and
  /// pane nodes.
  private shownBefore?: ShownRows;
  /// Per-chat replace count (`noteReplace`).
  private readonly replaces = new Map<string, number>();
  /// The selected chat's attach out; a machine-back row then waits for it (`copyBack`).
  private attachOut?: { sessionId: string };
  /// Each session/machine the row named mid-attach; the page is none of the others (`attach`).
  private attachWatch?: AttachWatch;
  /// `open`'s early attach (`askEarly`).
  private earlyAttach?: EarlyAttach;
  /// Draft fetched with that attach (`askEarly`) for `readDraft`, saving a relaunch round trip
  /// (draftSettleHold.ts).
  private earlyDraft?: { sessionId: string; socket: WebSocket | undefined; read: Promise<unknown>; at: number };
  /// `createdAt` of pre-attach rows (`drawKeptTail`), if the tail says.
  private drawnGeneration?: number;
  /// Carried seq (`resumeCarried`), only for `drawnGeneration` check; merged as reconnect's.
  private carriedThrough = 0;
  /// acpmux segment of the streaming row.
  private streamingSegment?: { row: string; segment: string };
  /// Fork's pre-attach row seq (forkTail.ts `forkedThrough`), checked on attach.
  private drawnForkThrough?: number;
  readonly handoff = new HandoffClient(
    (method, params) => this.request(method, params, 15000),
    () => this.emit(),
  );
  /// Presence/typing (multiplayer/presenceClient.ts), only if attach sends `presence`; goes to
  /// multiplayer/LivePresence.tsx, not the snapshot.
  readonly presence = new PresenceClient(
    (method, params) => this.request(method, params, 15000),
    () => shownPresence.set(this.presence.chat, this.presence.presence),
  );
  readonly permissions = new PermissionGroupClient(
    (method, params) =>
      this.request(method, params, method === PERMISSION_GROUP_OPS.groups ? CHAT_OPEN_PROGRESS_MS : 15_000),
    () => {
      for (const group of this.permissions.state.groups)
        for (const item of group.items) if (item.state !== "pending") this.groupedPermissions.delete(item.permissionId);
      // Groups may land after asks drew; a grouped ask shows only as the group's card.
      if (this.permissions.state.supported && this.permissions.state.ready) this.dropGroupedAsks();
      if (!this.permissions.state.supported && !this.pendingPermission)
        this.pendingPermission = [...this.groupedPermissions.values()].at(-1);
      this.emit();
    },
  );
  private forking = false;
  /// See `cancelFork`.
  private forkCancelled = false;
  /// Fork start; `forkPending`.
  private forkPendingSince?: number;
  /// Chat showing fork pending/Cancel.
  private forkPendingFrom?: string;
  /// The pending fork is a model switch (`forkTo`); `forkPending.switching`.
  private forkPendingSwitch = false;
  /// Fork's Cancel name (hub/fork_cancel.rs).
  private forkCancelToken?: string;
  private streamingAssistant?: string;
  /// Store-served open assistant rows settled by a step-boundary `usage_update`, mapped to text
  /// length at settlement so a later chunk growing that row resumes `streaming: true`.
  private storeUsageSettled = new Map<string, number>();
  /// Memoized settled row clones keyed by row id to keep referential identity on unchanged renders.
  private storeUsageSettledRows = new Map<string, { sourceVersion: number; row: AcpmuxRow }>();
  /// Timestamp (`event.at`) of a step-boundary `usage_update` heard on a hold before the store's
  /// first window arrived; consumed once when `fromStore.rows.length > 0`.
  private pendingStoreUsageAt?: number;
  /// For hub/claim_check.rs.
  private lastReplyRow?: string;
  private streamingAssistantMessageId?: string;
  /// Input came mid-message: only its chunks (same `messageId`, or any text till the next step)
  /// stay in the row.
  private assistantCut = false;
  /// Cut includes the person's steer (`assistantCut`): next words draw below it (#45049). Notices,
  /// other agents or harness lines don't: one message, one bubble, so "Worked for" never hides
  /// the reply's start (cmux#65928).
  private personCut = false;
  /// A reply whose row ended at something that is not a step of the agent's (a turn end or summary the
  /// same message's text then outran, a background turn's end, a subagent's group, a segment acpmux
  /// numbered again): the next chunk of that message goes on in its row, so one message is one bubble
  /// (Leo, 2026-11-22: "you also basically said the same thing"; images/1157.png, 1158.png). A real
  /// step (a thought, a call the person sees, a plan, a compaction, a card) clears it.
  private pausedReply?: { row: string; messageId: string };
  /// Last named reply row (`messageId` present) in the current turn: survives an interleaved tool
  /// call or permission card (`endAssistantSegment`) so a chunk carrying the exact same `messageId`
  /// continues in the same assistant row instead of slicing one Markdown message mid-word.
  private lastNamedReply?: { row: string; messageId: string; cutByActivity?: boolean };
  /// Newest chunk seq per reply row; chunks at or below it are refolds and add nothing.
  private replyChunkSeq = new Map<string, number>();
  /// Chunks appended to each reply row (seq + text), so `turn_result.errorChunkSeqs` can hide
  /// echoed harness error chunks without dropping earlier legitimate reply text.
  private replyChunks = new Map<string, Array<{ seq: number; text: string }>>();
  private chunkSeqRow = new Map<number, string>();
  private suppressedErrorChunkSeqs = new Set<number>();
  private streamingActivity?: string;
  /// Last "still compacting" per row; one within COMPACTION_REPEAT_WINDOW is the same, even past
  /// a turn start or forced Stop.
  private compactionHeardAt = new Map<string, number>();
  private supersededMessageIds = new Set<string>();
  private supersededRowIds = new Set<string>();
  /// A message's rows (tool calls split).
  private messageRows = new Map<string, string[]>();
  /// Each call's row, for late updates.
  private toolRows = new Map<string, string>();
  /// Calls still running when a prompt reset `toolRows`, by call id: the row each draws in. Their
  /// updates still come (Claude Code's call ends after a notice it woke on landed as a prompt),
  /// and one that finds no row leaves its row running for good: "Sending message to ... 2m 9s"
  /// that never cleared, and the reply after it gone (Leo, 2026-11-21: "there's just way too many
  /// commands that it just keeps on going through"). Read only by updates, never by a call's
  /// start, so a call id an adapter reuses in a later prompt still opens its own row (cx-jzhka).
  private openCalls = new Map<string, string>();
  /// Per-prompt tool id scope, so paging never joins turns reusing an id.
  private toolRowScopes = new Map<string, string>();
  private currentToolScope?: string;
  /// Calls' first/newest-text held seqs (`holdLive`).
  private streamedOutputs = new Map<string, { first: number; last?: number }>();
  /// Rows a shed kept across its cut (`shedOlderHeld`): a turn-long call or its reply.
  /// `aside`: older records a fold needs to redraw it (`rebuild`), like `turnOpener` — the call's
  /// opener (plus newest whole output if unheld) or the reply's first chunk with pre-cut text.
  /// `earlier`: output lines an older page restores (`foldOlder`).
  private splits = new Map<string, HeldSplit>();
  /// Openers of calls missing early output.
  private earlierOutputOpeners = new WeakSet<EventRecord>();
  /// Background-end reactions per call (`attachReaction`).
  private reactions = new Map<string, { reaction: AcpmuxBackgroundReaction; row?: string }>();
  private reactionOrigins = new Map<string, string>();
  /// Each background shell's command and helper, by its call (`background_task_update`), so a
  /// background turn can cite one whose call is not in the chat's transcript (a helper's); and the
  /// lines of the background turns by the call that started their task (`backgroundSource`): a
  /// task that ends more than once (a monitor's ticks) starts several.
  // null means a later command identified the provisional task label as its raw shell line.
  private backgroundSources = new Map<
    string,
    Omit<AcpmuxBackgroundSource, "description"> & { description?: string | null }
  >();
  private sourceLines = new Map<string, string[]>();
  private freshReactions = new Set<string>();
  /// TodoWrite calls a checklist stands for (cx-ncc.80): no tool row; nor plumbing (hiddenTools.ts).
  private planCalls = new Set<string>();
  /// A background finish's turn (conversation/bgDoneNotice.ts), by prompt id: whether
  /// it failed, and its turn id once named, since a `turn_result` may name only the turn.
  private bgDoneTurns = new Map<string, { failed: boolean; turnId?: string }>();
  /// A turn-opening prompt ends prior background turns (reason `prompt`, hub/background_turn.rs).
  /// acpmux keeps them in memory; a restart or hot swap lost the end, hiding later replies
  /// (design/transcript-oddities.md T2).
  private promptEndsBackground(event: EventRecord): void {
    for (const id of this.rows.openBackgroundsBefore(event.seq)) {
      if (this.bgDoneTurns.has(id)) this.endBgDoneTurn(event, id, "prompt");
      else
        this.reduceBackgroundTurn(event, {
          id,
          state: "ended",
          quiet: isQuietReply(this.rows.backgroundReply(id)),
          trigger: this.rows.get(backgroundTurnRowId(id))?.background?.trigger ?? "system",
          reason: "prompt",
        });
    }
  }
  /// Ends a background finish's turn (`bgDoneTurns`) at result or person's message (`reason`).
  /// Quiet if the task succeeded and the reply is one short line, no question or link
  /// (`isQuietReply`); else the report draws below (backgroundTurns.ts `headsBackground`).
  private endBgDoneTurn(event: EventRecord, id: string, reason: "result" | "prompt"): void {
    const turn = this.bgDoneTurns.get(id);
    if (!turn) return;
    this.bgDoneTurns.delete(id);
    this.reduceBackgroundTurn(event, {
      id,
      state: "ended",
      quiet: !turn.failed && isQuietReply(this.rows.backgroundReply(id)),
      trigger: "task_notification",
      reason,
    });
  }
  /// Subagent stop reasons; survive rebuilds, not sessions.
  private subagentStops = subagentStops();
  /// Subagent group rows (subagentFold.ts).
  private subagents = new SubagentFold(this.subagentStops);
  /// Plan build card rows (planBuildRows.ts).
  private planBuilds = new PlanBuildRows();
  private readonly listener: Listener;
  private hiddenTurnListener?: HiddenTurnListener;
  private host: AcpmuxHostConfig;
  /// A purge owns the selected chat's removal; select no other chat.
  private purgingSessionId?: string;
  /// Purge done while selected: a later `purged` notification must not select another chat and
  /// undo the tab close. Cleared by any other selection.
  private purgedSessionId?: string;
  /// Last `selectFallbackSession` leave and its generation: Archive's close tells it from later navigation.
  private fallback?: { from: string; generation: number };
  private peers: string[] = [];
  /// SSH/Cloud picker sections, environments.ts.
  private peerKinds: Record<string, "ssh" | "cloud"> = {};
  private peerCloudRegistries: Record<string, string> = {};
  private peerConnected: Record<string, boolean> = {};
  /// `agentLogin` (peerAgentLoginFromStatus): gates sign-in card (agentLoginSupported).
  peerAgentLogin: Readonly<Record<string, boolean>> = {};
  private peerStates: Record<string, string> = {};
  /// acpmux peer link state (linkState.ts).
  private peerLinks: Record<string, PeerLinkDetail> = {};
  private peerResources: NonNullable<AcpmuxSnapshot["peerResources"]> = {};
  private peerGroups: NonNullable<AcpmuxSnapshot["peerGroups"]> = {};
  private defaultMachine: string | null = null;
  /// Per-peer status: why a chat isn't listed.
  private peerStatus: Record<string, PeerStatus> = {};
  private reconnectTimer?: number;
  private reconnectDelay = 250;
  /// Backoff resets only if it stayed up (`lostRetryDelay`).
  private connectedAt = 0;
  /// Reconnect skipped while hidden.
  private reconnectOwed = false;
  /// Quiet watch (`quietCheck`): last record time, empty checks, timer.
  private chatEventAt = 0;
  private quietChecks = 0;
  private quietTimer?: ReturnType<typeof setTimeout>;
  /// Last `wake`: focus+visibility ask once.
  private wokeAt = 0;
  /// On drop: Swift re-handshakes; a restarted daemon has new port/token.
  private readonly onLost?: () => void;
  private opening = false;
  private hasConnected = false;
  private closed = false;
  /// Replay: no socket, still publishes seeks.
  private replayMode = false;
  /// Guest page: no socket; draws until `dispose`.
  private fedMode = false;
  private selectionGeneration = 0;
  /// Repair read out; new ends widen `repairTurns`.
  private turnRepairOut = false;
  private turnRepairNext?: TurnRepair;
  /// Last attach, and acpmux's accepted view.
  private attaching: Promise<unknown> = Promise.resolve();
  private shownToAcpmux?: { sessionId: string; visible: boolean; attending: boolean; cutoverSeq?: number };
  /// Persisted seen cursor (hub/seen.rs).
  private cursor?: { sessionId: string; seq: number | null };
  /// Newest row shown; held away, sent back.
  private onScreen?: { sessionId: string; seq: number };
  /// Last seen write; deduped, cursor only grows.
  private sentSeen?: { sessionId: string; seq: number };
  private viewSync: Promise<void> = Promise.resolve();
  /// Generation whose attach landed (resync)
  private attachedGeneration = -1;
  /// Kept tail ends mid-turn (`keptMidTurn`): published as `tailMidTurn` until acpmux says if it runs.
  private tailMidTurn?: { sessionId: string; generation: number };
  /// Running turn's items at first draw and attach (`noteReadWork`).
  private readWork: { session: string; generation: number; attached: boolean; items: Map<string, number> } | undefined;
  private historyExhausted = false;
  /// Following latest (`setFollowing`): only then `shedOlderHeld` drops, never what's in view.
  private following = true;
  /// Rows in view (`inViewNow`, null when following): kept whole, plus HELD_KEPT below, by `shedNewerHeld`.
  /// Unset: no newest shed.
  readerView?: () => readonly string[] | null | undefined;
  /// Newest records shed (`shedNewerHeld`) until `loadNewer` or `returnToLatest`. Held ends at `after`;
  /// `live` is newest seq heard. `fold`: fold state at held end (`FOLD_TURN_KEYS`; undefined between turns),
  /// for reads forward. `prompts`: changed prompts for the rail (`shownLaterPrompts`).
  private newerLeft?: { after: number; live: number; fold?: Record<string, unknown>; prompts: InternalPromptHead[] };
  /// `loadNewer`/`returnToLatest` in flight.
  private loadingNewer?: Promise<void>;
  /// Shed prompts, oldest first; the rail keeps ticks. Columns, not a head object a prompt: a grown chat's 50k shed
  /// prompts held 7.8 MB a chat as a Map of heads (bench/chat-100k-flat.bench.ts grown x5 HEAP_RETAINERS).
  private shedPrompts: PromptHeads = PromptHeads.EMPTY;
  private shedSteerByPromptId = new Map<string, number>();
  private shedPromptsVersion = 0;
  /// Steer promptIds withdrawn by a held `steer_withdrawn` record so an older `promptIndex` page
  /// split before the withdrawal never leaves a ghost tick on the rail.
  private withdrawnSteerIds = new Set<string>();
  private withdrawnSteerVersion = 0;
  /// Shed never cuts above (`setKeepFrom`).
  private keepFromRow?: string;
  /// Its `at`: id-less rows (folds, date lines, headers; turns.ts) keep held records from it on.
  private keepFromAt?: number;
  /// Generation shed while following (`shedOlderHeld`): no `loadOlder` until scrolled away.
  private shedFollowingGeneration?: number;
  /// Count of next mid-turn shed (`HELD_RETRY`)
  private shedRetryAt = 0;
  /// A turn's end waiting for the view to draw its fold before it sheds (`shedAfterFold`): the fold draws the
  /// turn's records in a few rows, so the row the view kept from before it is not the one it keeps from after.
  private foldShed?: ReturnType<typeof setTimeout>;
  /// Running turn's opening seq: under `HELD_KEPT` sheds at `turn_result`. Undefined: opened unheld.
  private turnOpenedSeq?: number;
  /// Oldest held `native_history`: older end.
  private nativeSeed?: { seq: number; before: number; mark?: string };
  /// Next older native page end (`historyEpoch`); 0: none or no pages.
  private nativeNext?: { epoch: number; before: number; mark?: string };
  /// Bumped when the older end moves (kept tail dropped by attach); stale older pages are dropped.
  private historyEpoch = 0;
  /// Older page in flight (scroll re-asks).
  private loadingOlder?: Promise<void>;
  /// During older fold: prior first seq.
  private foldingBelow: number | undefined;
  /// During older fold: stamped chunk rows → held reply row (`joinStampedReplies`).
  private stampedJoins = new Map<string, string>();
  /// After a failed older page: no per-frame retry.
  private olderRetryAt = 0;
  private readonly olderDelay = new OlderPageDelay();
  /// Socket loss voids older pages: late replies mustn't restart backoff.
  private olderPagingEpoch = 0;
  /// `_acpmux/harnesses_changed` (profile, models); catalog re-reads (followHarnessChanges).
  onHarnessesChanged?: () => void;
  /// `catalog.changed`: the page re-reads.
  onCatalogChanged?: () => void;
  /// For session-info/processes.ts
  private readonly processListeners = new Set<(process: unknown) => void>();
  private readonly raceListeners = new Set<(race: RaceRecord) => void>();
  /// Context prompt in flight.
  private contextInFlight = false;

  private constructor(
    host: AcpmuxHostConfig,
    listener: Listener,
    onLost?: () => void,
    private readonly openSocket: OpenSocket = (url, protocols) => new WebSocket(url, protocols),
    private readonly gitRoute: GitRoute = "native",
    /// ACP inspector log (wire.ts).
    private readonly wire: AcpWireLog = acpWire,
  ) {
    this.host = host.sessionId ? { ...host, sessionMustExist: true } : host;
    this.listener = listener;
    this.onLost = onLost;
    this.selectedSessionId = host.sessionId;
    this.stopWantAll = onWantAllSessions(() => this.readAllSessions());
    if (typeof document !== "undefined") {
      document.addEventListener("visibilitychange", this.showChanged);
      const stopHiddenAttr = observeRootAttributes(document, [PAGE_HIDDEN_ATTRIBUTE], this.showChanged);
      this.stopVisibility = () => {
        document.removeEventListener("visibilitychange", this.showChanged);
        stopHiddenAttr();
      };
      if (!pageShown()) this.trimHiddenMemory();
    }
    // Early: only listening pages hear scrolls.
    pageScrollQuiet();
    this.stopAttention = pageAttention()?.subscribe(this.attentionChanged);
    // Hand over on pagehide too, so a closed/reloaded tab leaves its chat warm for the next
    // (as keptAttachments.ts does chips); else only chats switched off reach the host.
    if (typeof window !== "undefined") {
      window.addEventListener("pagehide", this.pageWentAway);
      // Online: `reconnectNow`, one `wake`. Not `focus`: switching back mustn't re-read (shared-projections.md).
      window.addEventListener("online", this.cameOnline);
    }
  }

  private pageWentAway = (): void => {
    this.rememberCurrentTail(false);
  };

  /// Prewarmed tab adopts `sessionId` (`acpmux-session-adopt`, AgentPaneView+SessionAdopt.swift)
  /// as if handshaken: missing says so, no fallback; reconnect reopens. Switch: `chat.select`.
  bindToSession(sessionId: string): void {
    this.host = { ...this.host, sessionId, newSession: false, sessionMustExist: true };
  }

  /// Prewarmed tab adopts a new chat's seed (`acpmux-seed-adopt`, AgentPaneSeedAdopter.swift) as if
  /// handshaken with it: no session yet, and its `session/new` takes the seed's folder, harness and
  /// model, none of the New Tab page's (a seed without one starts with none).
  seedNewChat(seed: { cwd?: string; harness?: string; model?: string }): void {
    const {
      cwd: _cwd,
      harness: _harness,
      model: _model,
      sessionId: _session,
      sessionMustExist: _must,
      ...rest
    } = this.host;
    this.host = {
      ...rest,
      newSession: true,
      ...(seed.cwd ? { cwd: seed.cwd } : {}),
      ...(seed.harness ? { harness: seed.harness } : {}),
      ...(seed.model ? { model: seed.model } : {}),
    };
  }

  /// Failed attach: tail leaves, pane says unreadable; `forget` also drops it here and on host.
  /// Unlisted chats keep it, drawn under why (`drawMissingTail`) (Leo, 2026-11-05: "how we're
  /// losing track of these things").
  private dropDrawnTail(sessionId: string, forget: boolean): void {
    if (forget) forgetTail(sessionId);
    this.peerCopy = undefined;
    this.copyLive = undefined;
    this.events = [];
    this.streamedOutputs.clear();
    this.splits.clear();
    this.queue = [];
    this.drewKeptTail = false;
    this.rebuild();
    this.emit(this.socket?.readyState === WebSocket.OPEN ? "failed" : "disconnected");
  }

  /// Adopt: `bindToSession`, then open as `chat.select`. Unlisted: missing (chatUnavailable.ts);
  /// failed empty open says so. Returns `select`'s answer.
  async adoptSession(asked: string): Promise<string | undefined> {
    // Opened by name (sender chip): adopt the one listed chat by it (`chatNamedBy`).
    const sessionId = chatNamedBy(asked, this.sessions).session ?? asked;
    this.bindToSession(sessionId);
    const listed = () => this.sessions.some((session) => session.sessionId === sessionId);
    // Unlisted chat opens without the list: its attach proves it (`attachedBeforeList`). Relist only
    // on failure, to tell missing from failed: list pages on the same socket slowed the attach (HQ#5914).
    const generation = this.selectionGeneration + 1;
    try {
      return await this.select(sessionId, true);
    } catch (error) {
      // Another chat's detail: select() left it.
      const leftBySelect = this.selectionGeneration === generation + 1 && this.selectedSessionId === undefined;
      // Only a read list lacking it means missing; older: `listOne`.
      const relisted = listed()
        ? false
        : await this.refreshSessions()
            .then(async (settled) => {
              if (settled && !listed()) await this.listOne(sessionId);
              return settled;
            })
            .catch(() => false);
      if (this.closed) return undefined;
      // The read drops a lacking chat (`selectFallbackSession`); at open: missing.
      const stillOpen = generation === this.selectionGeneration && this.selectedSessionId === sessionId;
      // Newer selection wins over old fallback.
      const leftByRead =
        this.fallback?.from === sessionId &&
        this.fallback.generation === generation + 1 &&
        this.fallback.generation === this.selectionGeneration &&
        this.selectedSessionId === undefined;
      const stillLeft =
        leftBySelect && this.selectionGeneration === generation + 1 && this.selectedSessionId === undefined;
      if (relisted && !listed() && (stillOpen || leftByRead || stillLeft)) return this.adoptedMissing(sessionId);
      // Not missing (listed, or unread list): drop the kept tail; nothing drawn: pane says failed.
      if (generation === this.selectionGeneration && this.selectedSessionId === sessionId) {
        if (this.drewKeptTail) this.dropDrawnTail(sessionId, listed());
        else this.emit(this.socket?.readyState === WebSocket.OPEN ? "failed" : "disconnected");
      }
      throw error;
    }
  }

  /// Neither attached nor listed: pane says missing (chatUnavailable.ts), never empty.
  private async adoptedMissing(sessionId: string): Promise<undefined> {
    this.rememberCurrentTail();
    this.selectedSessionId = undefined;
    this.selectionGeneration += 1;
    this.resetSessionState("adopted chat missing");
    this.noteMissing(sessionId);
    this.missingReason = "notListedAtOpen";
    // Unlisted name (`HOST/NAME`): acpmux resolves.
    this.missingAmbiguous = chatNamedBy(sessionId, this.sessions).ambiguous;
    if (!this.missingAmbiguous) this.resolveMissing(sessionId);
    // Last-read rows under why (`drawMissingTail`); select()'s tail stays during redraw.
    const drew = this.drawMissingTail(sessionId);
    if (drew) this.emit();
    // Its machine, and tail from the app host (another tab read it).
    if (this.missingPeer === undefined || !drew) {
      await readHostTail(sessionId).catch(() => undefined);
      if (this.missingSession === sessionId && this.missingPeer === undefined) this.missingPeer = keptPeer(sessionId);
      if (!drew && this.missingSession === sessionId && this.selectedSessionId === undefined)
        this.drawMissingTail(sessionId);
    }
    this.emit();
    void this.refreshPeers()
      .catch(() => undefined)
      .then(() => {
        if (!this.closed && !this.snapshotHold) this.emit();
      });
    return undefined;
  }

  /// Hand the shown chat to the host for `chat.openTab`; still selected, else it opens cold.
  handOverCurrentTail(): void {
    this.rememberCurrentTail();
  }

  /// Shown chat for `chat.subagentPane`, carried in `handOver`, not a separate `chat.tail` that could
  /// land after the pane read (#36650).
  tailHandOver(): TailHandOver | undefined {
    const kept = this.rememberCurrentTail(true, false);
    const tail = kept && hostTailOf(kept.tail);
    if (kept && tail) return { sessionId: kept.sessionId, tail };
    // Nothing fits: host hears it (empty tail forgets).
    if (kept) this.rememberCurrentTail();
    return undefined;
  }

  /// Offline replay client (replay/ReplayScreen.tsx); `seekReplay` seeks; never sends.
  static replay(sessionId: string, events: EventRecord[], listener: Listener): AcpmuxDirectClient {
    const client = new AcpmuxDirectClient({ protocolVersion: 1, transport: "acpmux-bridge", sessionId }, listener);
    client.closed = true;
    client.replayMode = true;
    client.events = events
      .filter((event) => event.seq > 0 && (event.sessionId ?? sessionId) === sessionId)
      .sort((a, b) => a.seq - b.seq);
    client.replaySorted = client.events;
    client.replayThrough = 0;
    return client;
  }

  /// Forward folds new events; back refolds from start.
  seekReplay(throughSeq: number): void {
    const from = this.replayThrough ?? 0;
    if (throughSeq === from) return;
    this.replayThrough = throughSeq;
    if (throughSeq < from) this.rebuild();
    else if (this.events === this.replaySorted) {
      // Sorted: a step costs only its events.
      const events = this.events;
      let at = 0;
      let high = events.length;
      // ends: a binary search; `high - at` halves each pass
      while (at < high) {
        const middle = (at + high) >> 1;
        if (events[middle]!.seq <= from) at = middle + 1;
        else high = middle;
      }
      for (; at < events.length && events[at]!.seq <= throughSeq; at += 1) {
        const event = events[at]!;
        this.lastSeq = event.seq;
        this.firstSeq ??= event.seq;
        this.reduce(event);
      }
    } else
      for (const event of this.events) {
        if (event.seq <= from || event.seq > throughSeq) continue;
        this.lastSeq = event.seq;
        this.firstSeq ??= event.seq;
        this.reduce(event);
      }
    this.emit("replay");
  }

  /// Offline client fed one chat (guest/shareSocket.ts) via `feed`; never sends.
  static fed(sessionId: string, listener: Listener): AcpmuxDirectClient {
    const client = new AcpmuxDirectClient({ protocolVersion: 1, transport: "acpmux-bridge", sessionId }, listener);
    client.closed = true;
    client.fedMode = true;
    // Not ours to hand over: no listeners.
    client.stopPageListeners();
    return client;
  }

  /// Restored tab's history pre-handshake: tail fold, no live status/queue/permission.
  static retainedSnapshot(sessionId: string, tail: KeptTail): AcpmuxSnapshot | undefined {
    if (
      (tail.summary?.sessionId !== undefined && tail.summary.sessionId !== sessionId) ||
      (tail.turnOpener?.sessionId !== undefined && tail.turnOpener.sessionId !== sessionId) ||
      tail.events.some((event) => event.sessionId !== undefined && event.sessionId !== sessionId)
    )
      return undefined;
    let snapshot: AcpmuxSnapshot | undefined;
    const client = AcpmuxDirectClient.fed(sessionId, (value) => {
      snapshot = value;
    });
    try {
      const { status: _status, retry: _retry, queue: _queue, ...past } = tail.summary ?? {};
      if (client.drawKeptTail(sessionId, { ...tail, summary: tail.summary && past, queue: [] }) === 0) return undefined;
      client.drewKeptTail = true;
      client.emit("connecting");
      return snapshot;
    } finally {
      client.dispose();
    }
  }

  /// Next likely switch with no rows yet: listed, newest first, kept tail, not shown/cold/stored
  /// (`chatRows`)/warmed. Running ones too: earlier turns fold the same (`keepSame`).
  private nextToWarm(): string | undefined {
    if (this.closed || this.fedMode || !pageShown()) return undefined;
    // ends: one pass over the listed chats
    const recent = [...this.sessions]
      .filter((session) => session.sessionId && session.sessionId !== this.selectedSessionId)
      .sort((a, b) => Number(b.updatedAt ?? 0) - Number(a.updatedAt ?? 0))
      .slice(0, READ_AHEAD_RECENT);
    // WARMED_ROWS_KEPT newest only: more evicts.
    let folds = 0;
    for (const session of recent) {
      const sessionId = session.sessionId;
      if (this.leftRows.has(sessionId) || session.coldArchive || this.chatRows.holds(sessionId)) continue;
      const tail = keptTail(sessionId);
      if (!tail || olderThanShown(sessionId, tail)) continue;
      if (++folds > WARMED_ROWS_KEPT) return undefined;
      if (!this.warmedRows.has(sessionId) && tail !== this.warmedTails.get(sessionId)) return sessionId;
    }
    return undefined;
  }

  /// Prefolds a kept tail into `warmedRows` (as `retainedSnapshot`). Safe: open keeps only equal
  /// rows (`OrderedRows.keepSame`). Undefined if nothing to fold.
  warmRows(sessionId: string): WarmedChat | undefined {
    if (this.closed || this.fedMode || sessionId === this.selectedSessionId) return undefined;
    const tail = keptTail(sessionId);
    if (!tail || olderThanShown(sessionId, tail) || this.chatRows.holds(sessionId)) return undefined;
    // Refold waits for a new tail.
    this.warmedTails.delete(sessionId);
    this.warmedTails.set(sessionId, tail);
    // ends: shrinks to READ_AHEAD_RECENT
    while (this.warmedTails.size > READ_AHEAD_RECENT) this.warmedTails.delete(this.warmedTails.keys().next().value!);
    const client = AcpmuxDirectClient.fed(sessionId, () => undefined);
    // As `drawKeptTail`, reads listed entry.
    client.sessions = this.sessions;
    try {
      const { status: _status, retry: _retry, queue: _queue, ...past } = tail.summary ?? {};
      if (client.drawKeptTail(sessionId, { ...tail, summary: tail.summary && past, queue: [] }) === 0) return undefined;
      const rows = client.rows.sorted();
      this.warmedRows.delete(sessionId);
      this.warmedRows.set(sessionId, new Map(client.rows));
      // ends: shrinks to WARMED_ROWS_KEPT
      while (this.warmedRows.size > WARMED_ROWS_KEPT) this.warmedRows.delete(this.warmedRows.keys().next().value!);
      const family = client.summary?.family;
      const harness = client.summary?.harness ?? client.summary?.sessionStart?.harness;
      const configModel = client.summary?.configOptions?.find(
        (opt) => opt.category === "model" || opt.id === "model",
      )?.currentValue;
      const model =
        client.summary?.model ?? client.summary?.confirmedModel ?? client.summary?.sessionStart?.model ?? configModel;
      return {
        sessionId,
        rows,
        family: typeof family === "string" ? family : undefined,
        ...(typeof harness === "string" && { harness }),
        ...(typeof model === "string" && { model }),
      };
    } finally {
      client.dispose();
    }
  }

  /// Folds `nextToWarm` one per idle slot to `onWarmed`; re-asked after read-ahead/switch.
  private scheduleWarm(): void {
    if (this.warmIdle || this.warmListeners.size === 0 || this.nextToWarm() === undefined) return;
    this.warmIdle = whenIdle(() => {
      this.warmIdle = undefined;
      const sessionId = this.nextToWarm();
      const warmed = sessionId === undefined ? undefined : this.warmRows(sessionId);
      if (warmed) for (const listener of this.warmListeners) listener(warmed);
      if (sessionId !== undefined) this.scheduleWarm();
    });
  }

  /// Shaped by useTurnActions.ts `shapeAhead`
  onWarmed(listener: (warmed: WarmedChat) => void): () => void {
    this.warmListeners.add(listener);
    this.scheduleWarm();
    return () => {
      this.warmListeners.delete(listener);
      if (this.warmListeners.size === 0) {
        this.warmIdle?.();
        this.warmIdle = undefined;
      }
    };
  }

  /// Ends `fed`: no draws, even queued frames. Its row store's host leaves the document's chat-rows
  /// receiver too: the constructor added it (`ChatSource`), and a host left there kept the whole client,
  /// its folded rows and records alive for the page's life. `warmRows` folds one fed client per idle
  /// slot for each listed chat that ran on, so a New Tab page or warm spare beside busy chats grew its
  /// renderer without bound (about 130 KB a warm on the state-growth probe; GBs within the hour on a
  /// host with dozens of running agents), and every row change was routed past every leaked host.
  dispose(): void {
    this.disposed = true;
    this.frameSnapshot = undefined;
    this.stopPageListeners();
    this.chatRows.dispose();
  }

  /// Folds `fed` records. `snapshot` replaces; `older` prepends, refolds; `live` folds newer, one
  /// draw per frame.
  feed(events: EventRecord[], mode: "snapshot" | "older" | "live"): void {
    const sessionId = this.selectedSessionId;
    const own = events
      .filter((event) => event.seq > 0)
      .map((event) => ({ ...event, sessionId }))
      .sort((a, b) => a.seq - b.seq);
    if (this.disposed) return;
    if (mode !== "live") {
      const first = this.firstSeq ?? Number.POSITIVE_INFINITY;
      this.events = mode === "snapshot" ? own : [...own.filter((event) => event.seq < first), ...this.events];
      this.rebuild();
      this.emit();
      return;
    }
    for (const event of own) {
      if (event.seq <= this.lastSeq) continue;
      this.holdLive(event);
      this.lastSeq = event.seq;
      this.firstSeq ??= event.seq;
      this.reduce(event);
    }
    const schedule = AcpmuxDirectClient.scheduleFrame;
    if (!schedule) return this.emit();
    if (this.frameSnapshot !== undefined) return;
    this.frameSnapshot = "connected";
    schedule(() => {
      if (this.frameSnapshot !== undefined && !this.disposed) this.drawFrame(() => this.emit());
    });
  }

  /// Draws the frame's snapshot (`draw`) in the frame that delivers it, so a record is on screen in
  /// the next frame and not the one after (CMUX-571). A turn's start or end is the exception: it draws
  /// as the renderer schedules it, a task after the frame, because the send's motion and the turn
  /// end's fold (conversation/turnEndFold.ts) read the rows drawn before the swap and start their
  /// clocks on the frame after it; committed inside the frame, the fold's first frames went by in
  /// the work that follows the swap (turn-end-fold-browser: the copy's fade skipped from 1 to 0).
  private drawFrame(draw: () => void): void {
    const commit = AcpmuxDirectClient.commitInFrame;
    if (commit && this.workingNow() === this.drawnWorking) commit(draw);
    else draw();
  }

  /// All transcript events, for replay.
  async recordedEvents(sessionId: string): Promise<EventRecord[]> {
    // Rust replay adapter's page size; dedup by seq (cursor may repeat a boundary record).
    const events = new Map<number, EventRecord>();
    // ends: `after` advances or throws; last page returns.
    for (let after = 0; ;) {
      const page = await this.typed("_acpmux/events", {
        sessionId,
        afterSeq: after,
        limit: 400,
        kinds: ["transcript"],
      });
      const batch = records(page?.events);
      let through = Math.max(after, page.pageThrough ?? 0);
      for (const event of batch) {
        if (event.seq > 0 && !events.has(event.seq)) events.set(event.seq, event);
        through = Math.max(through, event.seq);
      }
      if (!page.hasMore) return [...events.values()].sort((a, b) => a.seq - b.seq);
      if (through <= after) throw new Error("journal_replay_cursor_stalled");
      after = through;
    }
  }

  /// Bound to connection+selection, mid-page too.
  async conversationEvents(isCurrent: () => boolean): Promise<EventRecord[]> {
    const sessionId = this.selectedSessionId;
    const generation = this.selectionGeneration;
    const connection = this.socket;
    const current = () =>
      !this.closed &&
      this.socket === connection &&
      generation === this.selectionGeneration &&
      this.selectedSessionId === sessionId &&
      isCurrent();
    if (!sessionId) throw new Error("conversation_export_no_session");
    return recordedConversationEvents(
      sessionId,
      {
        detail: async () => {
          // Events is pane-bridge allowed; avoids native-only session detail.
          const page = await this.typed("_acpmux/events", {
            sessionId,
            afterSeq: 0,
            limit: 1,
            kinds: ["transcript"],
          });
          return { lastSeq: page.lastSeq };
        },
        page: async (params) => {
          const page = await this.typed("_acpmux/events", params);
          return { events: records(page.events), hasMore: page.hasMore };
        },
      },
      current,
    );
  }

  static async connect(
    host: AcpmuxHostConfig,
    listener: Listener,
    onLost?: () => void,
    openSocket?: OpenSocket,
    gitRoute?: GitRoute,
    wire?: AcpWireLog,
    carried?: CarriedChat,
    hiddenTurnListener?: HiddenTurnListener,
  ): Promise<AcpmuxDirectClient> {
    const client = new AcpmuxDirectClient(host, listener, onLost, openSocket, gitRoute, wire);
    client.hiddenTurnListener = hiddenTurnListener;
    if (carried) client.resumeCarried(carried);
    try {
      await client.open();
      return client;
    } catch (error) {
      client.close();
      throw error;
    }
  }

  /// Lost connection's chat (`CarriedChat`), taken once for the next client.
  takeCarried(): CarriedChat | undefined {
    const carried = this.carried;
    this.carried = undefined;
    return carried;
  }

  private carryOver(): CarriedChat | undefined {
    const sessionId = this.selectedSessionId;
    if (!sessionId || this.events.length === 0 || this.replayThrough !== undefined || this.newerLeft) return undefined;
    if (this.attachedGeneration !== this.selectionGeneration || this.peerCopy !== undefined) return undefined;
    return {
      sessionId,
      events: [...this.events],
      rows: this.drawn?.sessionId === sessionId ? this.drawn.rows : this.rows.sorted(),
      generation: this.rowsGeneration,
      peer: this.rowsPeer,
      summary: this.provenSummary(),
      turnOpener: this.turnOpener,
      historyExhausted: this.historyExhausted,
      queue: this.queue,
      configSeq: this.configSeq,
      usageFromSeq: this.usageFromSeq,
      promptRowKeys: new Map(this.promptRowKeys),
      optimisticPromptRows: new Map(this.optimisticPromptRows),
      optimisticPromptTexts: new Map(this.optimisticPromptTexts),
      queueAuthors: new Map(this.queueAuthors),
      lastSeq: this.lastSeq,
      firstSeq: this.firstSeq,
      gapSeqs: (() => {
        const gaps = [...this.gapReads.values()].filter((gap) => gap.sessionId === sessionId).map((gap) => gap.seq);
        const whole = this.wholeSeq(sessionId);
        if (whole < this.lastSeq && !gaps.includes(whole)) gaps.push(whole);
        return gaps;
      })(),
      nativeNext:
        this.nativeNext?.epoch === this.historyEpoch
          ? { before: this.nativeNext.before, mark: this.nativeNext.mark }
          : undefined,
    };
  }

  /// Seeds from the lost client's chat (`CarriedChat`): rows kept (`shownBefore`); attach merges
  /// and reads only missed (`resumeAfter`). Own chat only.
  private resumeCarried(carried: CarriedChat): void {
    if (carried.sessionId !== this.selectedSessionId || this.events.length > 0) return;
    this.events = [...carried.events];
    this.rowsGeneration = carried.generation;
    this.rowsPeer = carried.peer;
    this.summary = carried.summary;
    this.turnOpener = carried.turnOpener;
    this.historyExhausted = carried.historyExhausted;
    this.queue = carried.queue;
    this.configSeq = carried.configSeq;
    this.usageFromSeq = carried.usageFromSeq;
    for (const [key, value] of carried.promptRowKeys) this.promptRowKeys.set(key, value);
    for (const [key, value] of carried.optimisticPromptRows) this.optimisticPromptRows.set(key, value);
    for (const [key, value] of carried.optimisticPromptTexts) this.optimisticPromptTexts.set(key, value);
    for (const [key, value] of carried.queueAuthors) this.queueAuthors.set(key, value);
    const shown: ShownRows = {
      sessionId: carried.sessionId,
      rows: carried.rows,
      peer: carried.peer,
      generation: carried.generation,
    };
    this.shownBefore = shown;
    this.rebuild();
    // As the lost client had: resume after first hole (`wholeSeq`); older pages continue.
    this.lastSeq = Math.max(this.lastSeq, carried.lastSeq);
    if (carried.firstSeq !== undefined) this.firstSeq = Math.min(this.firstSeq ?? carried.firstSeq, carried.firstSeq);
    for (const seq of carried.gapSeqs) this.gapReads.set(++this.gapReadKeys, { sessionId: carried.sessionId, seq });
    if (carried.nativeNext) this.nativeNext = { epoch: this.historyEpoch, ...carried.nativeNext };
    // Attach checks the session: a recreated same-id session drops these rows.
    this.drawnGeneration = carried.generation;
    this.carriedThrough = this.wholeSeq(carried.sessionId);
    // Rows are read: no load state/fade.
    this.attachedGeneration = this.selectionGeneration;
    this.drewKeptTail = true;
    this.drawn = shown;
    // Kept until attach (`noteReplace`).
    this.shownBefore = shown;
  }

  private async open(): Promise<void> {
    if (this.opening || this.closed) return;
    this.browserDeviceReady = false;
    this.workspaceRead += 1;
    this.browserWorkspaces = undefined;
    if (this.host.browserDevice) {
      this.browserSignInWatch ??= subscribeBrowserSignIn(this.browserSignInChanged);
      if (this.host.transport !== "acpmux-websocket" || !this.host.endpoint) throw browserDeviceError();
      this.browserIdentity = prepareBrowserDevice(new URL(this.host.endpoint));
    }
    this.features.clear();
    this.opening = true;
    // New socket re-proves feature and origin.
    this.origin = "pending";
    this.ownerCloud = false;
    this.peerEvents.configure(undefined);
    this.defaultMachine = null;
    // Reconnect owns the copy's attach; a back-row waits (`copyBack`), no double.
    if (this.peerCopy && this.peerCopy.sessionId === this.selectedSessionId) this.peerCopy.attaching = true;
    // Earlier copy attaches defer to this on failure.
    let mine = ++this.copyAttaches;
    // Another tab's chat: ask the host's tail now, during connect, no extra trip (tailCache.ts). Own read is newer.
    const cold = this.selectedSessionId;
    if (
      !this.host.browserDevice &&
      cold &&
      this.events.length === 0 &&
      this.lastSeq === 0 &&
      this.peerCopy?.sessionId !== cold
    )
      void this.drawTailWhileConnecting(cold, this.selectionGeneration);
    // Bridge: host knows daemon.
    const url = new URL(this.host.endpoint ?? BRIDGE_URL);
    const protocols = this.host.token ? tokenProtocols(this.host.token) : undefined;
    this.wire.lifecycle("connecting", {
      endpoint: this.host.endpoint ? redactEndpoint(this.host.endpoint) : BRIDGE_URL,
      sessionId: this.selectedSessionId,
    });
    const openingSocket = await new Promise<WebSocket>((resolve, reject) => {
      const socket = this.openSocket(url, protocols);
      this.socket = socket;
      // A new connection starts the daemon's count anew.
      this.budget.reset();
      // New socket: new hidden episode (`hiddenHole`).
      this.hostHidden = false;
      this.hiddenHole = undefined;
      this.quietHiddenHole = undefined;
      let opened = false;
      // Binary frames inflating, ordered.
      let inflating: Promise<void> | undefined;
      socket.onopen = () => {
        opened = true;
        this.daemonLastFrameAt = Date.now();
        this.daemonProvedAt = this.daemonLastFrameAt;
        this.daemonProbe = undefined;
        this.daemonProbeRefused = false;
        this.resetRequestCheck();
        this.wire.lifecycle("open");
        acpmuxPerf.markLaunch("socketOpen");
        resolve(socket);
      };
      socket.onerror = () => {
        // Timed-out open (`openError`, `native.timed_out`) retries as recovery.
        const openError = opened ? undefined : (socket as { openError?: Error }).openError;
        if (openError) this.wire.lifecycle("error", { message: openError.message });
        else this.wire.lifecycle("error", { message: opened ? "WebSocket error" : "Unable to connect" });
        this.opening = false;
        reject(openError ?? new Error(translate("error.connectFailed")));
      };
      socket.onclose = (event?: CloseEvent) => {
        // Frames arrived before close are read first: an inflating reply is applied, not interrupted.
        if (inflating) {
          const onclose = socket.onclose;
          const closeAfter = () => onclose?.call(socket, event as CloseEvent);
          void inflating.then(closeAfter, closeAfter);
          inflating = undefined;
          return;
        }
        // `recoverStall` already took lost path.
        if (this.socket !== socket || this.closed || this.endedSocket === socket) return;
        this.wire.lifecycle("close", {
          code: event?.code,
          reason: event?.reason || undefined,
          wasClean: event?.wasClean,
          established: opened,
        });
        if (!opened) {
          this.opening = false;
          reject(new Error(translate("error.closedBeforeConnect")));
          return;
        }
        this.connectionEnded(socket, `close ${event?.code ?? "?"}${event?.reason ? ` ${event.reason}` : ""}`);
      };
      // A replaced socket still answers its requests; only peer notes drop. Refs/rows are per-connection (chatDeltas.ts).
      const deltas = new ChatDeltas();
      // Binary frames (`frameCompression`) inflate async; later frames wait, keeping order.
      socket.binaryType = "arraybuffer";
      const read = (raw: string) =>
        acpmuxPerf.timed("client.receive", () => this.receive(raw, this.socket !== socket, deltas));
      socket.onmessage = (message) => {
        const data: unknown = message.data;
        if (typeof data === "string" && !inflating) return read(data);
        const text =
          typeof data === "string"
            ? Promise.resolve(data)
            : inflateFrame(data as ArrayBuffer).catch((error: unknown) => {
                this.wire.lifecycle("error", { message: `compressed frame: ${(error as Error)?.message ?? error}` });
                return undefined;
              });
        const turn: Promise<void> = (inflating ?? Promise.resolve()).then(async () => {
          const raw = await text;
          if (raw !== undefined) read(raw);
          if (inflating === turn) inflating = undefined;
        });
        inflating = turn;
      };
    }).catch((error: unknown) => {
      this.releaseCopyAttach(mine);
      this.dropTailDrawnWhileConnecting(error);
      throw error;
    });
    // Pane keeps what it shows until the open reads: no half-read frame.
    const hold = this.holdSnapshots(OPEN_HOLD_MS);
    this.openHold = hold;
    let early: EarlyAttach | undefined;
    try {
      if (this.browserIdentity) {
        await connectBrowserDevice(this.browserIdentity, (method, params, deadline) =>
          this.request(method, params, deadline),
        );
        if (this.closed || this.socket !== openingSocket || openingSocket.readyState !== WebSocket.OPEN)
          throw browserDeviceError();
        this.browserDeviceReady = true;
      }
      // A new connection's daemon may grant the row store one before it refused (rows/chatSource.ts).
      this.chatRows.connecting();
      // Progress threshold: a mute daemon gets `armDaemonLiveness`, not a stuck handshake.
      const initializing = this.request(
        "initialize",
        initializeParams({ compression: frameCompression(this.host) }),
        AcpmuxDirectClient.DAEMON_PROBE_AFTER_MS,
      );
      acpmuxPerf.markLaunch("initialized");
      // 0-RTT open (like TLS 1.3 early data): attach and draft read ride with the handshake. acpmux
      // runs a connection's requests in order, binding the handshake first (server/mod.rs). The guess
      // (`HandshakeGuess`) is checked on answer (`guessHeld`); other reads wait. Browser devices ask after.
      const guess: HandshakeGuess | undefined = this.browserIdentity
        ? undefined
        : { capabilities: this.chatRows.hostSaidOn() ? GUESSED_HELD : GUESSED_SETTLED, local: this.guessLocalOrigin() };
      if (guess) early = this.askEarly(guess);
      const initialized = await initializing;
      // After initialize: the relay wants the LocalApp token first (actionTrace.ts,
      // cmux-agent-pane-policy check.rs).
      actionTrace.connect((method, params) => this.request(method, params));
      this.canFork = servesOperation(initialized, FORK_OP);
      const features = initialized?._meta?.acpmux?.features;
      this.features = new Set(
        Array.isArray(features) ? features.filter((value): value is string => typeof value === "string") : [],
      );
      const capabilities = initialized?._meta?.acpmux?.capabilities;
      this.capabilities = Array.isArray(capabilities) ? new Set(capabilities.map(String)) : undefined;
      // Before `guessHeld`: a daemon with no chat rows on is not asked for them (rows/chatSource.ts).
      this.chatRows.surfaces(initialized?._meta?.acpmux?.v2Surfaces);
      this.sessionPages.follows = this.capabilities?.has(LIST_FOLLOW_CAPABILITY) === true;
      this.sessionPages.usageAlone = this.capabilities?.has(USAGE_CAPABILITY) === true;
      const extensions = initialized?._meta?.acpmux?.extensions;
      this.extensions = Array.isArray(extensions) ? extensions.map(String) : [];
      this.localOrigin = initialized?._meta?.acpmux?.origin === "local";
      // `queue_approve`: owner Approve/Decline; `queue_get`: held prompt.
      this.queueApproval = Array.isArray(features) && features.includes("queueApproval");
      this.queueGet = Array.isArray(features) && features.includes("queueGet");
      const origin = initialized?._meta?.acpmux?.origin;
      this.origin = origin === "local" || origin === "remote" || origin === "peer" ? origin : "unknown";
      this.ownerCloud = this.origin === "remote" && initialized?._meta?.acpmux?.ownerCloud === true;
      // Every client of this daemon follows this list from its cursor; a restart answers reset.
      this.sessionPages.share(
        [
          this.host.transport,
          this.host.endpoint ?? "",
          this.origin,
          this.ownerCloud ? "cloud" : "",
          ...(this.browserIdentity ? [this.browserIdentity.cacheKey] : []),
        ].join("\u0000"),
      );
      this.handoffSupported = supportsHandoff(initialized);
      this.peerEvents.configure(initialized);
      const groupedPermissionsSupported = supportsPermissionGroups(initialized);
      if (!groupedPermissionsSupported) this.groupedPermissions.clear();
      this.permissions.configure(groupedPermissionsSupported);
      // Machines, list, attach and its reads go at once; acpmux runs them in parallel
      // (server/mod.rs): one round trip (Leo, 2026-10-29: "as in i want ours to load fast too :(").
      if (early && guess) {
        if (this.guessHeld(early, guess)) early.sent.reads ??= this.startAttachReads(early.sessionId);
        else {
          this.wire.lifecycle("attach asked with the handshake missed it, asked again", {
            sessionId: early.sessionId,
          });
          early.sent.missed = true;
          this.dropEarly(early, true);
          early = undefined;
        }
      }
      const peersSince = this.peerEvents.statusStarted();
      const peersRead = this.request("_acpmux/status", {})
        .catch(() => undefined)
        .then((status) => {
          // A late read on a closed or replaced socket must not touch the next connection.
          if (this.closed || openingSocket !== this.socket || openingSocket.readyState !== WebSocket.OPEN) return;
          this.readPeers(status, peersSince);
          if (!this.opening && !this.snapshotHold) this.emit();
        });
      const listRead = this.sessionPages.first();
      // Awaited below; silenced.
      listRead.catch(() => undefined);
      early ??= this.askEarly();
      acpmuxPerf.markLaunch("attachSent");
      // Chat's row if its attach beat the list: open on it, list settles behind.
      const attachedRow = early && (await this.attachedBeforeList(early, listRead));
      let first = attachedRow ? undefined : await listRead;
      // A lagged watch restarted the list: read our own page, never the whole list.
      for (let tries = 0; !attachedRow && first === undefined && tries < 3 && !this.closed; tries += 1)
        first = await this.sessionPages.first();
      // After `_acpmux/watch`, so no peer note slips; unawaited (#27755). Attach-drawn
      // opens read once the list settles.
      if (this.peerEvents.supported) {
        if (attachedRow) void listRead.then(ignore, ignore).then(() => this.refreshPeerStatesAndEmit());
        else void this.refreshPeerStatesAndEmit();
      }
      if (attachedRow)
        this.sessions = [
          attachedRow,
          ...this.sessions.filter((session) => session.sessionId !== attachedRow.sessionId),
        ];
      // Live notices can arrive while status is pending, before this first page is installed.
      // Keep their newer rows (and purges) when replacing the previous list. The pane follows from
      // this page's cursor; a linked chat older than the page is asked by itself (`listOne`), never
      // by reading the whole list (Leo, 2026-11-04: "never ... acceptable ... linear time growth
      // degradation"): at 10,000 chats that read was about 1 MB for each pane opened.
      else if (first) {
        this.sessions = this.sessionPages.settle(first.sessions);
        this.sessionPages.done(first.run);
        if (this.selectedSessionId !== undefined) await this.listOne(this.selectedSessionId);
      }
      this.listedSessions = !attachedRow && (first !== undefined || this.sessions.length > 0);
      // A known local chat draws from its attach, not waiting on status; remote, peer and
      // missing chats need it to pick a peer copy or explain availability.
      const localChat =
        this.localOrigin &&
        this.selectedSessionId !== undefined &&
        this.sessions.some(
          (session) => session.sessionId === this.selectedSessionId && typeof session.peer !== "string",
        );
      if (!localChat) await peersRead;
      // The tab may name a row off this page; chatNamedBy checks it aliases the chat.
      const tabSession = first?.tab;
      if (
        tabSession !== undefined &&
        this.selectedSessionId !== undefined &&
        tabSession !== this.selectedSessionId &&
        !this.sessions.some((session) => session.sessionId === this.selectedSessionId)
      )
        await this.listOne(tabSession);
      // A tab keyed by chat name or harness id opens that listed chat, rebound by
      // `onSessionChange`, not stuck on "Reconnecting…".
      const named =
        this.selectedSessionId !== undefined ? chatNamedBy(this.selectedSessionId, this.sessions) : undefined;
      if (named?.session !== undefined) {
        this.wire.lifecycle("tab session named", { asked: this.selectedSessionId, opened: named.session });
        this.selectedSessionId = named.session;
        this.selectionGeneration += 1;
        this.resetSessionState("open: named chat");
        // Persisted by `chat.persistSession`.
        this.rebound = named.session;
      }
      if (this.selectedSessionId && !this.sessions.some((session) => session.sessionId === this.selectedSessionId)) {
        // Refused; never the latest chat instead.
        if (this.host.sessionMustExist) {
          this.noteMissing(this.selectedSessionId);
          this.missingReason = "notListedAtOpen";
          this.missingAmbiguous = named?.ambiguous === true;
          if (!this.missingAmbiguous) this.resolveMissing(this.selectedSessionId);
        }
        const purging =
          this.selectedSessionId !== undefined &&
          (this.purgingSessionId === this.selectedSessionId || this.purgedSessionId === this.selectedSessionId);
        if (purging) this.purgedSessionId = undefined;
        const from = this.selectedSessionId;
        // Carried rows (`resumeCarried`) become the tail before the reset so `drawMissingTail`
        // redraws them (cmux#66204): a resumed Cloud machine may answer unlisted, and the tail map
        // holds only KEPT_TAILS.
        if (this.carriedThrough > 0 && !purging) {
          const carriedTail = this.currentTail(true);
          if (carriedTail) rememberTail(from, carriedTail, true, false);
        }
        this.selectedSessionId = this.host.sessionMustExist || purging ? undefined : this.sessions[0]?.sessionId;
        this.selectionGeneration += 1;
        this.fallback = { from, generation: this.selectionGeneration };
        this.resetSessionState("open: not listed");
        // The chat's machine, as the host kept it.
        const missing = this.missingSession;
        if (missing) {
          // Local miss: peer may be connecting. Device refusal is final.
          if (early?.sessionId === missing) {
            const generation = this.selectionGeneration;
            void early.sent.attaching.catch((error: unknown) => {
              const reason = chatOpenRefusal(error);
              if (
                !reason ||
                reason === "no_session" ||
                this.closed ||
                this.socket !== openingSocket ||
                this.selectionGeneration !== generation ||
                this.missingSession !== missing
              )
                return;
              this.openRefusal = reason;
              if (this.host.browserDevice) noteBrowserChatRefusal(reason);
              this.resetSessionState("unlisted chat refused");
              this.emit();
            });
          }
          await readHostTail(missing).catch(() => undefined);
          if (this.missingSession === missing && this.missingPeer === undefined) this.missingPeer = keptPeer(missing);
          if (this.missingSession === missing && this.selectedSessionId === undefined && this.drawMissingTail(missing))
            this.releaseSnapshots(hold);
        }
      }
      this.selectedSessionId = initialSession(
        this.selectedSessionId,
        this.sessions,
        this.host.newSession || this.missingSession !== undefined,
      );
      if (this.selectedSessionId) this.markSeen(this.selectedSessionId);
      this.seedListedSummary();
      // Same-session reconnect keeps its transcript.
      const sessionId = this.selectedSessionId;
      const generation = this.selectionGeneration;
      // Showing the Mac's copy: attach as a kept tail from its newest seq, never past a hole.
      const heldCopy = sessionId && this.peerCopy?.sessionId === sessionId ? this.peerCopy : undefined;
      if (heldCopy) {
        heldCopy.attaching = true;
        heldCopy.offline = false;
      }
      // A tail drawn while connecting is the open's; the attach overlays it, and late host
      // answers no longer draw.
      const earlyTail = this.earlyTail;
      const drawnEarly =
        sessionId !== undefined && earlyTail?.sessionId === sessionId && earlyTail.generation === generation
          ? earlyTail
          : undefined;
      // Once: a reconnect resumes from its own events.
      this.earlyTail = undefined;
      this.earlyTailWindow = undefined;
      // Already on screen: release the hold.
      if (drawnEarly) this.releaseSnapshots(hold);
      // Store chat, no hold now: v1 reads anew.
      if (sessionId && this.chatRows.holds(sessionId) && !this.chatRows.asks(this.capabilities)) {
        this.chatRows.close();
        this.resetSessionState("left the store");
      }
      // A window with `newerLeft` isn't whole: reconnect reads the newest page, as an open does.
      if (sessionId && this.newerLeft) this.resetSessionState("window reconnect");
      const resumeAfter =
        (heldCopy && !heldCopy.own) || drawnEarly ? 0 : sessionId ? this.wholeSeq(sessionId) : this.lastSeq;
      // Adopt the list's attach only for this chat on the machine the list names; else
      // (other chat or machine) attach anew.
      const adopted =
        early &&
        sessionId === early.sessionId &&
        generation === early.generation &&
        !heldCopy &&
        resumeAfter === 0 &&
        typeof this.sessions.find((session) => session.sessionId === sessionId)?.peer !== "string"
          ? early
          : undefined;
      if (early && !adopted) this.dropEarly(early);
      if (sessionId) {
        // Cold page only: draw the last-read chat while attach is out, from this page or the app
        // host (tailCache.ts: instant NEW TAB); a reconnect's events are newer. `own` rows (the
        // machine's) resume as a reconnect's.
        let keptThrough = (heldCopy && !heldCopy.own ? heldCopy.lastSeq : undefined) ?? drawnEarly?.through ?? 0;
        if (!heldCopy && !drawnEarly && resumeAfter === 0 && this.events.length === 0) {
          const hostTail = readHostTail(sessionId).catch(() => undefined);
          // An answered attach beats the host's tail: don't wait out `HOST_TAIL_READ_MS`.
          await (adopted ? Promise.race([hostTail, adopted.sent.attaching.then(ignore, ignore)]) : hostTail);
          // A switch meanwhile draws its own chat; these rows were this open's.
          if (generation === this.selectionGeneration && this.selectedSessionId === sessionId) {
            keptThrough = this.drawKeptTail(sessionId);
          }
          if (keptThrough === 0) keptThrough = await this.drawPeerCopy(sessionId, generation);
          if (keptThrough > 0) {
            // Set here: a tail with no rows is a cold open; don't tell the host rows show.
            this.drewKeptTail = true;
            this.emit("selected");
            this.releaseSnapshots(hold);
          }
        }
        let page: EventRecord[] = [];
        let forward: ForwardAttach | undefined;
        // The last attach sent decides the chat; earlier ones yield to it. Counted only when this
        // one is sent: a select that took over meanwhile keeps the chat.
        if (generation === this.selectionGeneration && this.selectedSessionId === sessionId) mine = ++this.copyAttaches;
        try {
          // Switch after the kept draw, attach after that; adopted: `sendAttachAfterSwitch`.
          if (!adopted && this.chatRows.asks(this.capabilities))
            await this.chatRows.choose(sessionId, this.capabilities);
          // A reconnect holding its own rows asks only what it missed (`ForwardAttach`, cmuxterm-hq#14027).
          forward =
            resumeAfter > 0 &&
            !heldCopy &&
            !drawnEarly &&
            !adopted &&
            this.carriedThrough === 0 &&
            !this.chatRows.holds(sessionId)
              ? { afterSeq: resumeAfter }
              : undefined;
          page = await this.attach(sessionId, generation, keptThrough, 1, adopted, forward);
        } catch (error) {
          // A newer attach took over: its outcome decides; this failure neither draws, clears nor fails.
          const superseded =
            mine !== this.copyAttaches ||
            generation !== this.selectionGeneration ||
            this.selectedSessionId !== sessionId;
          if (!superseded || this.socket?.readyState !== WebSocket.OPEN) {
            // Peer machine down: keep the drawn rows as the Mac's copy; reread when `sessionChanged`.
            const kept = await this.keepPeerCopy(sessionId, generation, error);
            // Unread chat: drop a host-drawn tail, as in `select`, and tell the pane, which else keeps
            // that snapshot.
            if (!kept && !superseded && keptThrough > 0) {
              forgetTail(sessionId);
              this.peerCopy = undefined;
              this.copyLive = undefined;
              this.events = [];
              this.streamedOutputs.clear();
              this.splits.clear();
              this.queue = [];
              // Rows gone: the host's frame is the failure, fading in like a first draw.
              this.drewKeptTail = false;
              this.rebuild();
              this.emit(this.socket?.readyState === WebSocket.OPEN ? "failed" : "disconnected");
            }
            if (!kept) throw error;
          }
        }
        const oldest = page.length > 0 ? Math.min(...page.map((event) => event.seq)) : 0;
        if (forward?.laid) {
          // The forward page fills every hole past the resume (`wholeSeq`); records beyond it are
          // gap-read from its end.
          for (const [key, gap] of this.gapReads)
            if (gap.sessionId === sessionId && gap.seq >= resumeAfter) this.gapReads.delete(key);
          const pageEnd = page.length > 0 ? Math.max(...page.map((event) => event.seq)) : resumeAfter;
          if (forward.hasMore)
            await this.fetchMissedEvents(sessionId, generation, pageEnd, false).catch((error: unknown) => {
              // Hole stays: only turns started after the log's end count as whole.
              if (generation === this.selectionGeneration && this.selectedSessionId === sessionId) {
                this.usageFromSeq = Math.max(this.usageFromSeq, (forward?.lastSeq ?? pageEnd) + 1);
                this.rebuildKeepingLiveState();
              }
              throw error;
            });
        } else {
          // The page fills holes it starts at or before: resume after it (`wholeSeq`). Clears carried ones too.
          if (oldest > 0)
            for (const [key, gap] of this.gapReads)
              if (gap.sessionId === sessionId && oldest <= gap.seq + 1) this.gapReads.delete(key);
          if (resumeAfter > 0 && oldest > resumeAfter + 1) {
            const bridge = this.fetchMissedEvents(sessionId, generation, resumeAfter, false).catch((error: unknown) => {
              // Gap stays: older usage isn't whole.
              if (generation === this.selectionGeneration && this.selectedSessionId === sessionId) {
                this.usageFromSeq = Math.max(this.usageFromSeq, oldest);
                this.rebuildKeepingLiveState();
              }
              throw error;
            });
            // A hole over `BRIDGE_MAX_SEQS` is read after the open; a failure stays in `gapReads`
            // for the next resume.
            if (bridgeTooWide(resumeAfter, oldest)) void bridge.catch(ignore);
            else await bridge;
          }
        }
      } else if (this.host.adopt && !this.missingSession) {
        await this.adoptChat(this.host.adopt);
      }
      // Reads tolerate failures, but a lost socket fails the handshake so the host retries.
      if (this.closed || openingSocket !== this.socket || openingSocket.readyState !== WebSocket.OPEN)
        throw new Error(translate("error.interrupted"));
      this.hasConnected = true;
      this.connectedAt = Date.now();
      // Reconnected: quiet watch restarts.
      this.chatEventAt = Date.now();
      this.quietChecks = 0;
      this.armQuietWatch();
      // Cold opens draw kept tails early again.
      connectFailedAfterEarlyTail = undefined;
      this.wire.lifecycle("connected", {
        sessionId: this.selectedSessionId,
        sessions: this.sessions.length,
      });
      this.emit("connected");
      if (allSessionsWanted()) this.readAllSessions();
      if (attachedRow) void this.listAfterOpen(listRead);
      this.scheduleReadAhead(READ_AHEAD_DELAY_MS);
    } catch (error) {
      this.wire.lifecycle("connect failed", {
        message:
          error instanceof SessionPageError
            ? `${error.message} (${error.detail})`
            : error instanceof Error
              ? error.message
              : String(error),
      });
      this.releaseCopyAttach(mine);
      this.dropTailDrawnWhileConnecting(error);
      this.socket?.close();
      throw error;
    } finally {
      // Handshake failed: drop its attach.
      if (early && this.earlyAttach === early) this.dropEarly(early, true);
      this.opening = false;
      this.releaseSnapshots(hold);
    }
  }

  /** Drops the previous session's state. */
  private resetSessionState(cause = "reset"): void {
    // Unsent prompts return as Not sent rows after the reset, from the host's store.
    queueMicrotask(() => void this.restoreUnsentPrompts());
    // Cleared rows make the next frame a full replace unless redrawn (`noteReplace`).
    if (this.drawn && this.drawn.rows.length > 0) {
      this.cleared = { ...this.drawn, cause, landings: this.attachLandings };
      this.shownBefore = this.drawn;
    }
    this.cancelTrustStart?.();
    if (this.startupAdmission && this.startupAdmission.sessionId !== this.selectedSessionId)
      this.startupAdmission = undefined;
    // No chat now (`leave`, missing): close its store sub; a switch closes in `choose`.
    if (this.selectedSessionId === undefined) this.chatRows.close();
    // Typing and presence stop now, so no keystroke reaches the old chat.
    this.presence.detached();
    // Settle other chats' `awaitResent`.
    for (const [settle, sessionId] of this.resendWaits) if (sessionId !== this.selectedSessionId) settle();
    // Stop watching its children.
    this.offerChildren.reset(this.socket?.readyState === WebSocket.OPEN);
    this.clearStop();
    this.runningTurnId = undefined;
    this.stoppingEnded();
    this.events = [];
    this.streamedOutputs.clear();
    this.splits.clear();
    this.turnOpener = undefined;
    this.turnPrompt = undefined;
    this.turnCompacts = false;
    this.historyExhausted = false;
    this.newerLeft = undefined;
    this.loadingNewer = undefined;
    this.shedPrompts = PromptHeads.EMPTY;
    this.shedSteerByPromptId.clear();
    this.shedPromptsVersion += 1;
    this.nativeSeed = undefined;
    this.nativeNext = undefined;
    this.olderRetryAt = 0;
    this.olderDelay.cancel();
    // Nothing drawn, so no kept tail drawn.
    this.drewKeptTail = false;
    this.keptStoreTurn = undefined;
    this.settled = undefined;
    this.earlyTail = undefined;
    this.tailMidTurn = undefined;
    this.peerCopy = undefined;
    this.copyLive = undefined;
    this.drawnGeneration = undefined;
    this.drawnForkThrough = undefined;
    this.rowsGeneration = undefined;
    this.rowsPeer = undefined;
    // An in-flight page drops on landing.
    this.loadingOlder = undefined;
    this.rows.clear();
    this.clearIndexedHistory();
    this.latestRecap = undefined;
    this.planBuilds.clear();
    this.memoryEarly.clear();
    this.presetApprovals.clear();
    this.surge = undefined;
    this.presetApprovalRemoved.clear();
    this.queueAuthors.clear();
    this.queueEdited.clear();
    // Held text was the old chat's.
    this.queueTextReads.clear();
    this.forkedAtSeq = undefined;
    this.runChanges = [];
    this.runChangeRows.clear();
    this.latestStart = undefined;
    for (const id of this.failedPrompts.keys()) this.clearedBySwitch.add(id);
    for (const id of this.clearedBySwitch) {
      if (this.clearedBySwitch.size <= 256) break;
      this.clearedBySwitch.delete(id);
    }
    this.failedPrompts.clear();
    for (const { timers } of this.deliveries.values()) timers.forEach(clearTimeout);
    this.deliveries.clear();
    this.firstSeq = undefined;
    this.carriedThrough = 0;
    this.promptIndex?.cancel?.();
    this.promptIndex = undefined;
    this.lastSeq = 0;
    this.gapReads.clear();
    // A `lagOwed` marker for an out attach stays.
    this.lagReadOwed = undefined;
    this.lagRead = undefined;
    this.quietHiddenHole = undefined;
    this.clockOffset = undefined;
    this.summary = undefined;
    this.autoResumedAttempt = undefined;
    this.cacheCompactPrompt = false;
    this.configSeq = 0;
    this.limitsSeq = 0;
    this.usageLimitsSeq = 0;
    this.limitsVersion += 1;
    this.goalSeq = 0;
    this.forgetSuggestion();
    this.usage = undefined;
    this.turnTokens = undefined;
    this.turnTokenSplit = undefined;
    this.usageFromSeq = Infinity;
    this.queue = [];
    this.queueWithdrawn = [];
    this.turnOpen = false;
    this.turnEndSeen = false;
    this.turnStartedAtMs = undefined;
    this.turnModelHeardAtMs = undefined;
    this.turnPromptAtMs = undefined;
    this.lastReplyRow = undefined;
    this.streamingAssistant = undefined;
    this.streamingAssistantMessageId = undefined;
    this.storeUsageSettled.clear();
    this.storeUsageSettledRows.clear();
    this.pendingStoreUsageAt = undefined;
    this.assistantCut = false;
    this.personCut = false;
    this.pausedReply = undefined;
    this.lastNamedReply = undefined;
    this.replyChunkSeq.clear();
    this.replyChunks.clear();
    this.chunkSeqRow.clear();
    this.suppressedErrorChunkSeqs.clear();
    this.streamingActivity = undefined;
    this.optimisticPromptRows.clear();
    this.promptRowKeys.clear();
    this.optimisticPromptTexts.clear();
    this.optimisticPromptAttachments.clear();
    this.optimisticPromptParts.clear();
    this.optimisticPromptInputs.clear();
    this.retryInputs.clear();
    this.queuedSends.clear();
    this.steersOnStart.clear();
    this.startSteerPromptIds.clear();
    this.waitingSteers = [];
    this.interrupting = undefined;
    this.awaiting = undefined;
    this.endedTurns.clear();
    this.supersededTurns.clear();
    this.retiredCompactionTurnId = undefined;
    this.retiredCompactionSeq = undefined;
    this.compactionFenceSeq = undefined;
    this.continuations.clear();
    this.steerRows.clear();
    if (this.withdrawnSteerIds.size > 0) {
      this.withdrawnSteerIds.clear();
      this.withdrawnSteerVersion += 1;
    }
    this.stoppingTurn = undefined;
    this.lateSteers = [];
    this.promptsShown.clear();
    this.sentFromPrompts.clear();
    this.inboxClaimRows.clear();
    this.retryAttachments.clear();
    this.supersededMessageIds.clear();
    this.supersededRowIds.clear();
    this.messageRows.clear();
    this.offerRows.clear();
    this.receivedOffers.clear();
    this.toolRows.clear();
    this.openCalls.clear();
    this.toolRowScopes.clear();
    this.currentToolScope = undefined;
    this.reactions.clear();
    this.reactionOrigins.clear();
    this.freshReactions.clear();
    this.backgroundSources.clear();
    this.sourceLines.clear();
    this.planCalls.clear();
    this.compactionHeardAt.clear();
    this.subagentStops = subagentStops();
    this.frozenSubagentViews = undefined;
    this.subagents = new SubagentFold(this.subagentStops);
    this.pendingPermission = undefined;
    this.waitingPermissions.clear();
    this.pendingSecret = undefined;
    this.groupedPermissions.clear();
    this.openQuestions.clear();
    this.askedQuestions.clear();
    this.repliedWhileAsked.clear();
    this.lastUnanswered = undefined;
    this.askedPermissions.clear();
    this.heldEdits.clear();
    // Last visit's commands for `/`.
    this.commands = (this.selectedSessionId && knownCommands.get(this.selectedSessionId)) || [];
    this.commandsApplied = false;
    this.handoff.select(this.selectedSessionId);
    this.permissions.select(this.selectedSessionId);
  }

  /// Keeps the chat as last read for its next open (``KeptTail``) once its own events are
  /// drawn (not attaching or a `replayThrough` replay). `forThisPage` false: host only
  /// (tailCache.ts `rememberTail`); `toHost` false: `tailHandOver` does it. Returns kept.
  private rememberCurrentTail(
    forThisPage = true,
    toHost = true,
    hostAfterPaint = false,
  ): { sessionId: string; tail: KeptTail } | undefined {
    const sessionId = this.selectedSessionId;
    const tail = this.currentTail();
    // Store keeps a window (rows/chatSource.ts).
    if (!sessionId || !tail || this.chatRows.holds(sessionId)) return undefined;
    rememberTail(sessionId, tail, forThisPage, toHost, hostAfterPaint);
    if (forThisPage) {
      this.leftRows.delete(sessionId);
      this.leftRows.set(sessionId, new Map(this.rows));
      // ends: each pass deletes the oldest key, down to LEFT_ROWS_KEPT.
      while (this.leftRows.size > LEFT_ROWS_KEPT) this.leftRows.delete(this.leftRows.keys().next().value!);
    }
    return { sessionId, tail };
  }

  /// The tail once attached (newest `KEPT_EVENTS` and deps, or all with `whole`);
  /// undefined before or for a replay. `whole` also takes a `peerCopy` draw, carrying the copy
  /// (generation, `lastSeq`, offline) so an attach continues it.
  private currentTail(whole = false): KeptTail | undefined {
    const sessionId = this.selectedSessionId;
    if (!sessionId || this.events.length === 0 || this.replayThrough !== undefined || this.newerLeft) return undefined;
    const copy = whole && this.peerCopy?.sessionId === sessionId ? this.peerCopy : undefined;
    if (this.attachedGeneration !== this.selectionGeneration && !copy) return undefined;
    // Never cache records past an unfilled hole (`wholeSeq`): while a pane is hidden, turn ends
    // still advance `lastSeq` past omitted stream updates; caching them lets a reopened pane's
    // `settledAppend` assume the tail is whole through `lastSeq` and discard the missed reply.
    const wholeThrough = this.wholeSeq(sessionId);
    const held = wholeThrough < this.lastSeq ? this.events.filter((event) => event.seq <= wholeThrough) : this.events;
    if (held.length === 0) return undefined;
    // `KEPT_EVENTS` messages, chunks counted as one (`keptEvents`): raw, 400 records were
    // mere thinking fragments (Leo, 2026-11-08).
    const events = whole ? held : keptEvents(held);
    // A page starting mid-turn keeps its prompt, as attach does; else the cached frame
    // draws the turn unfolded, then folds it.
    const first = events[0];
    let turnOpener: EventRecord | undefined;
    if (first && !startsTurn(first)) {
      turnOpener = this.turnOpener;
      for (let index = held.length - events.length - 1; index >= 0; index -= 1) {
        const event = held[index]!;
        if (event.seq < first.seq && startsTurn(event)) {
          turnOpener = event;
          break;
        }
      }
    }
    return {
      ...(copy ? { peerCopy: { ...copy, attaching: false } } : {}),
      events,
      // Machine and session of the rows (`keptPeer`), so a later draw tells journals apart.
      summary: this.provenSummary(),
      turnOpener,
      // Exhausted only if whole, not cut.
      historyExhausted: this.historyExhausted && events.length === this.events.length && wholeThrough >= this.lastSeq,
      queue: this.queue,
      configSeq: this.configSeq,
      usageFromSeq: this.usageFromSeq,
    };
  }

  /// Hands the host acpmux's fork of `from` as its tail (forkTail.ts) so its tab opens drawn.
  /// `forThisPage`: also keep in this page's map, for an in-place fork (`forkTo`) that selects it here.
  /// Only for this page's attached local chat.
  private handOverForkTail(from: string, reply: Record<string, any>, forThisPage = false): void {
    if (from !== this.selectedSessionId || this.replayThrough !== undefined || this.rowsPeer !== undefined) return;
    if (this.attachedGeneration !== this.selectionGeneration) return;
    const wholeThrough = this.wholeSeq(from);
    const held = wholeThrough < this.lastSeq ? this.events.filter((event) => event.seq <= wholeThrough) : this.events;
    const tail = forkHistoryTail(
      {
        events: held,
        historyExhausted: this.historyExhausted && wholeThrough >= this.lastSeq,
        turnOpener: this.turnOpener,
      },
      // `session/fork`: `{sessionId, modes, configOptions}`, summary in `_meta.acpmux`.
      { ...reply?._meta?.acpmux, sessionId: reply.sessionId },
    );
    // Other page: host copy only. Same page (`forkTo`): page memory too, so `select` draws at once.
    if (tail) rememberTail(String(reply.sessionId), tail, forThisPage);
  }

  /// The kept tail's summary: the listed row, but with only the machine and session the rows
  /// are proven of; a `session_changed` merge may name another session's.
  private provenSummary(): Record<string, any> | undefined {
    if (!this.summary && !this.rowsPeer && this.rowsGeneration === undefined) return this.summary;
    const summary: Record<string, any> = { ...this.summary };
    delete summary.peer;
    delete summary.createdAt;
    if (this.rowsPeer) summary.peer = this.rowsPeer;
    if (this.rowsGeneration !== undefined) summary.createdAt = this.rowsGeneration;
    return summary;
  }

  /// Draws `sessionId` from its last visit for a switch's first frame; answers the kept
  /// tail's newest seq (0 if none) so the attach knows if its page continues it. Only the
  /// past is drawn (rows, history, queued text): running/idle comes from the live list, and
  /// no ask shows until the attach (an answered one must not return as a card).
  /// Draws peer chat `sessionId` from the Mac's copy (`_acpmux/peer_snapshot`, peerCopy.ts);
  /// answers its `lastSeq`, or 0: local chat, no copy/method, no reply in
  /// ``PEER_COPY_READ_MS``, or another generation than listed.
  private async drawPeerCopy(sessionId: string, generation: number, again = true): Promise<number> {
    // Moved-on selection: read nothing.
    if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return 0;
    const listed = this.sessions.find((session) => session.sessionId === sessionId);
    if (typeof listed?.peer !== "string" || !listed.peer) return 0;
    // Row updates meanwhile: back sets `copyBack`, any change sets `changed`.
    const reading = { sessionId, changed: false };
    this.peerCopyReading = reading;
    const reply = await Promise.race([
      this.typed("_acpmux/peer_snapshot", { sessionId }).catch(() => undefined),
      new Promise<undefined>((resolve) => setTimeout(() => resolve(undefined), PEER_COPY_READ_MS)),
    ]);
    if (this.peerCopyReading === reading) this.peerCopyReading = undefined;
    const changed = reading.changed;
    if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return 0;
    // Row changed meanwhile: read once more.
    const redo = () => (changed && again ? this.drawPeerCopy(sessionId, generation, false) : 0);
    // A reply of this session only (its own id or `HOST/id`).
    const named = reply as { sessionId?: unknown; qualifiedSessionId?: unknown } | undefined;
    if (named?.sessionId !== sessionId && named?.qualifiedSessionId !== sessionId) return redo();
    const read = peerCopyTail(reply, sessionId);
    // The session as listed now.
    if (!read || !this.copyOfRow(read.copy)) return redo();
    const current = this.sessions.find((session) => session.sessionId === sessionId);
    // Rows of another session (row changed meanwhile) go wholly, queue and unsent too.
    const held = this.peerCopy?.sessionId === sessionId ? this.peerCopy : undefined;
    // Unproven rows count as another's.
    const otherRows = held
      ? held.peer !== read.copy.peer || !sameGeneration(held.generation, read.copy.generation)
      : this.events.length > 0 &&
        (this.rowsPeer !== read.copy.peer || !sameGeneration(this.rowsGeneration, read.copy.generation));
    if (otherRows) this.resetSessionState("peer copy of another session");
    // From the reply, never a cache.
    const drawn = this.drawKeptTail(sessionId, read.tail);
    // `attaching` blocks another attach.
    if (drawn === 0) return 0;
    this.peerCopy = { ...read.copy, offline: current?.stale === true, attaching: true };
    // Attach continues from here (`keptThrough`).
    return Math.max(drawn, read.copy.lastSeq);
  }

  /// Whether `copy` matches its row now: same machine and generation (`createdAt`).
  private copyOfRow(copy: PeerCopy | undefined): copy is PeerCopy {
    const row = copy && this.sessions.find((session) => session.sessionId === copy.sessionId);
    return !!row && row.peer === copy.peer && sameGeneration(copy.generation, row.createdAt);
  }

  /// After a failed attach with the machine down (or socket dropped), a peer chat shows the
  /// Mac's copy, `offline`, and tells the pane (drawn copy, else read now over a cached tail).
  /// Live records go; next attach resumes from its newest seq, never past a hole. Answers if
  /// shown (copy or `attachIfBack` reread).
  /// Seq `sessionId` is whole through: `lastSeq`, clamped to any open hole (`gapReads`,
  /// `hiddenHole`, `quietHiddenHole`, queued `lagRead.again`, or failed `lagReadOwed`).
  private wholeSeq(sessionId: string): number {
    let seq = this.lastSeq;
    for (const gap of this.gapReads.values()) if (gap.sessionId === sessionId) seq = Math.min(seq, gap.seq);
    const generation = this.selectionGeneration;
    if (this.hiddenHole?.sessionId === sessionId && this.hiddenHole.generation === generation)
      seq = Math.min(seq, this.hiddenHole.afterSeq);
    if (this.quietHiddenHole?.sessionId === sessionId && this.quietHiddenHole.generation === generation)
      seq = Math.min(seq, this.quietHiddenHole.afterSeq);
    if (
      this.lagRead?.sessionId === sessionId &&
      this.lagRead.generation === generation &&
      this.lagRead.again !== undefined
    )
      seq = Math.min(seq, this.lagRead.again);
    if (this.lagReadOwed?.sessionId === sessionId && this.lagReadOwed.generation === generation)
      seq = Math.min(seq, this.lagReadOwed.afterSeq);
    return seq;
  }

  private async keepPeerCopy(sessionId: string, generation: number, error: unknown): Promise<boolean> {
    const selected = () => generation === this.selectionGeneration && this.selectedSessionId === sessionId;
    const kept = peerDown(error) || error instanceof StalledReadError || this.socket?.readyState !== WebSocket.OPEN;
    if (!selected() || !kept) return false;
    // Only a copy of the session listed now: one recreated or moved while the attach was out
    // goes, and the Mac's copy of the current session is read. The old session's rows, queue and
    // unsent prompts go too, as in `redrawPeerCopy`.
    const rowNow = this.sessions.find((session) => session.sessionId === sessionId);
    const held = this.peerCopy?.sessionId === sessionId ? this.peerCopy : undefined;
    const otherRows = held
      ? !this.copyOfRow(held)
      : (this.rowsGeneration !== undefined && !sameGeneration(this.rowsGeneration, rowNow?.createdAt)) ||
        (this.rowsPeer !== undefined && this.rowsPeer !== rowNow?.peer);
    if (otherRows) this.resetSessionState("peer copy kept: other rows");
    // The machine's own attach rows stay, marked a copy: the Mac's copy holds only newest
    // records, so swapping it in hid older rows.
    if (
      this.peerCopy?.sessionId !== sessionId &&
      !otherRows &&
      this.events.length > 0 &&
      // Attach-proven; a cold open's tail isn't.
      this.attachedGeneration === generation &&
      typeof rowNow?.peer === "string" &&
      this.rowsPeer === rowNow.peer &&
      sameGeneration(this.rowsGeneration, rowNow.createdAt)
    )
      this.peerCopy = {
        sessionId,
        peer: rowNow.peer,
        generation: this.rowsGeneration,
        lastSeq: this.wholeSeq(sessionId),
        capturedAt: this.events.at(-1)?.at,
        offline: true,
        own: true,
      };
    if (this.peerCopy?.sessionId !== sessionId && (await this.drawPeerCopy(sessionId, generation)) === 0)
      return this.attachIfBack(sessionId, generation);
    const copy = this.peerCopy;
    if (!selected() || copy?.sessionId !== sessionId || !this.copyOfRow(copy)) return false;
    copy.offline = true;
    copy.attaching = false;
    this.copyLive = undefined;
    if (this.events.some((event) => event.seq > copy.lastSeq)) {
      this.events = cutAfter(this.events, copy.lastSeq);
      this.lastSeq = Math.min(this.lastSeq, copy.lastSeq);
      this.rebuild();
    }
    this.emit("peer offline");
    this.reattachIfBack(sessionId);
    return true;
  }

  /// No copy after a failed attach, but the row said the machine was back (`copyBack`): read
  /// it once more from nothing. Answers if shown; failure is the open's.
  private async attachIfBack(sessionId: string, generation: number): Promise<boolean> {
    const row = this.sessions.find((session) => session.sessionId === sessionId);
    if (this.copyBack !== sessionId || !peerBack(row)) return false;
    if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return false;
    this.copyBack = undefined;
    // Hold the frame till the page is in.
    const hold = this.holdSnapshots(SWITCH_HOLD_MS);
    this.resetSessionState("peer back: read again");
    return this.attach(sessionId, generation, 0)
      .then(
        () => true,
        () => false,
      )
      .finally(() => this.releaseSnapshots(hold));
  }

  /// Whether the attached, idle chat is listed as another session than its rows: recreated
  /// (`createdAt`) or moved (`peer`); new records would land under them (`apply` keys on id,
  /// seq). No `createdAt` says nothing.
  private rowMovedOn(row: SessionSummary): boolean {
    if (this.attachedGeneration !== this.selectionGeneration || this.attachOut) return false;
    // No proven rows: nothing to compare, so no retry each row change.
    if (this.rowsPeer === undefined && typeof this.rowsGeneration !== "number") return false;
    const peer = typeof row.peer === "string" ? row.peer : undefined;
    if (peer !== this.rowsPeer) return true;
    return (
      typeof row.createdAt === "number" &&
      typeof this.rowsGeneration === "number" &&
      row.createdAt !== this.rowsGeneration
    );
  }

  /// Listed as another session (`rowMovedOn`): drop rows, read the new one from nothing behind
  /// a snapshot hold; one attach per change (`copyAttaches`), a reconnect's wins. Down: the
  /// Mac's copy (`keepPeerCopy`), else an error.
  private async reattachMovedRow(sessionId: string): Promise<void> {
    // As a switch: reads still out for the old session check their generation and land on nothing.
    const generation = ++this.selectionGeneration;
    const hold = this.holdSnapshots(SWITCH_HOLD_MS);
    this.resetSessionState("row moved on");
    // Voids in-flight older page (`fetchOlder`).
    this.historyEpoch += 1;
    const mine = ++this.copyAttaches;
    try {
      await this.attach(sessionId, generation, 0);
    } catch (error) {
      if (mine !== this.copyAttaches) return;
      if (await this.keepPeerCopy(sessionId, generation, error)) return;
      if (generation === this.selectionGeneration && this.selectedSessionId === sessionId)
        this.emit(this.socket?.readyState === WebSocket.OPEN ? "failed" : "disconnected");
    } finally {
      this.releaseSnapshots(hold);
    }
  }

  /// Its row said the machine was back mid-attach (`copyBack`): read again, once per row change.
  private reattachIfBack(sessionId: string): void {
    if (this.copyBack !== sessionId) return;
    this.copyBack = undefined;
    void this.reattachPeerCopy(sessionId);
  }

  /// The copy's machine is back: attach as on open over the rows (a joining page continues them,
  /// else replaces). Down again: stays offline; other failures drop it. One attach (`attaching`).
  private async reattachPeerCopy(sessionId: string): Promise<void> {
    const copy = this.peerCopy;
    if (!copy?.offline || copy.attaching || copy.sessionId !== sessionId) return;
    this.copyBack = undefined;
    copy.offline = false;
    copy.attaching = true;
    const generation = this.selectionGeneration;
    const mine = ++this.copyAttaches;
    // Own rows continue as after reconnect, gap read (`fetchMissedEvents`); frame holds till both
    // land or the copy is offline: no holed transcript.
    const hold = copy.own ? this.holdSnapshots(GAP_HOLD_MS) : undefined;
    try {
      const page = await this.attach(sessionId, generation, copy.own ? 0 : copy.lastSeq);
      const oldest = page.length > 0 ? Math.min(...page.map((event) => event.seq)) : 0;
      if (copy.own && oldest > copy.lastSeq + 1 && generation === this.selectionGeneration) {
        const bridge = this.fetchMissedEvents(sessionId, generation, copy.lastSeq, false);
        // Too wide (`BRIDGE_MAX_SEQS`): no hold; a failure stays open (`gapReads`).
        if (bridgeTooWide(copy.lastSeq, oldest)) void bridge.catch(ignore);
        else await bridge;
      }
    } catch (error) {
      // A reconnect's attach took over.
      if (mine !== this.copyAttaches) return;
      if (await this.keepPeerCopy(sessionId, generation, error)) return;
      if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return;
      this.dropPeerCopy(sessionId);
    } finally {
      if (hold !== undefined) this.releaseSnapshots(hold);
    }
  }

  /// Recreated while its machine is down: draw the Mac's copy of the new session offline, else
  /// off screen until the machine is back.
  private async redrawPeerCopy(sessionId: string): Promise<void> {
    const generation = this.selectionGeneration;
    // Frame holds till the new copy draws offline or drops: no empty pane, no fake-live frame.
    const hold = this.holdSnapshots(SWITCH_HOLD_MS);
    // Queue and unsent prompts too, as a switch.
    this.resetSessionState("peer copy redrawn");
    let offline = false;
    try {
      const drawn = await this.drawPeerCopy(sessionId, generation);
      const copy = this.peerCopy as PeerCopy | undefined;
      if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return;
      if (drawn === 0 || copy?.sessionId !== sessionId) {
        this.dropPeerCopy(sessionId);
        // A machine that came back meanwhile opens the chat itself.
        const row = this.sessions.find((session) => session.sessionId === sessionId);
        if (this.copyBack === sessionId && peerBack(row)) {
          this.copyBack = undefined;
          // A reconnect takes it over; down, the Mac's copy draws.
          const mine = ++this.copyAttaches;
          void this.attach(sessionId, generation, 0).catch(async (error: unknown) => {
            if (mine === this.copyAttaches) await this.keepPeerCopy(sessionId, generation, error);
          });
        }
        return;
      }
      copy.offline = true;
      copy.attaching = false;
      this.emit("peer offline");
      offline = true;
    } finally {
      this.releaseSnapshots(hold);
    }
    // After drawing: its read holds frames.
    if (offline) this.reattachIfBack(sessionId);
  }

  /// Open failed before the copy's attach answered: a back row reads it again (`sessionChanged`),
  /// unless a later attach took over.
  private releaseCopyAttach(mine: number): void {
    const copy = this.peerCopy;
    if (mine !== this.copyAttaches || !copy?.attaching || copy.sessionId !== this.selectedSessionId) return;
    copy.attaching = false;
    copy.offline = true;
    this.emit("peer offline");
  }

  /// The copy isn't the chat (other failure, recreated offline): drop it like a failed open.
  private dropPeerCopy(sessionId: string): void {
    forgetTail(sessionId);
    // Cursors too: a recreated session restarts its seqs.
    this.resetSessionState("peer copy dropped");
    this.rebuild();
    this.emit("failed");
  }

  /// Cold open: kept tail draws once the app host answers, socket still connecting (#32735);
  /// waiting for socket, `initialize` and list (each crossing the app's bridge) meant seconds of
  /// loading mark on a loaded Mac. The attach lays acpmux's page over (`attachWatched`); a
  /// failed attach or connect drops them (`dropTailDrawnWhileConnecting`); retries draw nothing early.
  /// Only the past draws: kept status, retry and queue wait for acpmux (a then-running chat must
  /// not look working).
  private async drawTailWhileConnecting(sessionId: string, generation: number): Promise<void> {
    if (connectFailedAfterEarlyTail === sessionId) return;
    this.earlyTailWindow = generation;
    // The host's copy can answer past `HOST_TAIL_READ_MS` (a paused Cloud machine's chat, read from cmux Cloud's
    // own copy over the network, cmux#66354): it still draws, while this open has drawn nothing of the chat.
    const late = (tail: KeptTail) => this.drawEarlyTail(sessionId, generation, tail);
    const held = keptTail(sessionId) ?? (await readHostTail(sessionId, late).catch(() => undefined));
    if (held) this.drawEarlyTail(sessionId, generation, held);
  }

  /// ``drawTailWhileConnecting``'s draw of `held`, while the open it was read for still draws nothing.
  private drawEarlyTail(sessionId: string, generation: number, held: KeptTail): void {
    if (
      connectFailedAfterEarlyTail === sessionId ||
      this.closed ||
      this.earlyTailWindow !== generation ||
      generation !== this.selectionGeneration ||
      this.selectedSessionId !== sessionId ||
      this.events.length > 0 ||
      this.lastSeq > 0 ||
      this.peerCopy !== undefined
    )
      return;
    // A chat kept while running, over the last launch's copy: the copy draws it working (its live line at the
    // bottom), and these rows cannot yet. Drawn, they took the copy's place at the handshake and dropped the live line
    // until the attach said the turn still runs, bringing it back a frame or two later (the settled-page bench's
    // restart.stream). The copy stays; the open draws the kept tail once the list says what the chat is doing.
    if (held.summary?.status === "running" && showsChatSnapshot()) return;
    const { status: _status, retry: _retry, queue: _queue, ...past } = held.summary ?? {};
    const through = this.drawKeptTail(sessionId, { ...held, summary: held.summary && past, queue: [] });
    if (through === 0) return;
    // Queue not drawn, but teammates' prompts keep their kept authors for later (as `drawKeptTail`).
    this.keepQueueAuthors(held.queue);
    this.earlyTail = { sessionId, generation, through };
    this.drewKeptTail = true;
    acpmuxPerf.markLaunch("tailWhileConnecting");
    // Ends the open's hold rather than after `initialize` and the list (hq#7289: ~900 ms at
    // relaunch). A chat the list lacks falls back or rebinds from these rows.
    this.emit("selected");
    if (this.openHold !== undefined) this.releaseSnapshots(this.openHold);
  }

  /// Open failed before attach: rows drawn while connecting go (the host keeps its tail). Not while
  /// acpmux is coming back (hostRetry.ts `hostIsReconnecting`): the next connect redraws them, no
  /// blank between (Leo, 2026-11-09: "the chat loading kinda flickered in and out").
  private dropTailDrawnWhileConnecting(error: unknown): void {
    if (hostIsReconnecting(error)) return;
    const early = this.earlyTail;
    if (!early || early.sessionId !== this.selectedSessionId) return;
    if (this.peerCopy?.sessionId === early.sessionId) return;
    connectFailedAfterEarlyTail = early.sessionId;
    this.earlyTail = undefined;
    this.tailMidTurn = undefined;
    this.events = [];
    this.streamedOutputs.clear();
    this.splits.clear();
    this.queue = [];
    this.copyLive = undefined;
    this.drewKeptTail = false;
    this.rebuild();
    this.emit("disconnected");
  }

  /// Unlisted tab chat (machine connecting or down): draw its last-read rows at once, why-absent
  /// over them, not an empty pane (Leo, 2026-11-05: "It should take a lot faster of a time to be
  /// loading, like within a few seconds, really"). Not live; `reopenMissing` attaches from it.
  /// True when drawn.
  private drawMissingTail(sessionId: string): boolean {
    if (this.openRefusal) return false;
    const kept = keptTail(sessionId);
    if (!kept || kept.events.length === 0) return false;
    // Rows only: no copy provenance (no attach while unlisted), no summary status (`workingNow`
    // would show a Stop).
    const { peerCopy: _copy, ...rows } = kept;
    if (
      this.drawKeptTail(sessionId, { ...rows, summary: rows.summary && { ...rows.summary, status: undefined } }) === 0
    )
      return false;
    // Machine absent: draws as kept, ended.
    this.tailMidTurn = undefined;
    this.copyLive = undefined;
    this.turnOpen = false;
    this.turnEndSeen = false;
    this.turnStartedAtMs = undefined;
    this.turnModelHeardAtMs = undefined;
    this.turnPromptAtMs = undefined;
    this.drewKeptTail = true;
    return true;
  }

  private drawKeptTail(sessionId: string, kept = keptTail(sessionId)): number {
    // A copy older than what this page showed is never drawn over it; wait for attach
    // (tailCache.ts `olderThanShown`).
    if (!kept || olderThanShown(sessionId, kept)) return 0;
    if (kept.peerCopy) this.peerCopy = { ...kept.peerCopy, attaching: true };
    this.drawnGeneration = typeof kept.summary?.createdAt === "number" ? kept.summary.createdAt : undefined;
    this.rowsGeneration = this.drawnGeneration;
    this.drawnForkThrough = kept.forkedThrough;
    const keptPeer = (kept.summary as { peer?: unknown } | undefined)?.peer;
    this.rowsPeer = typeof keptPeer === "string" ? keptPeer : undefined;
    const listed = this.sessions.find((session) => session.sessionId === sessionId);
    this.events = [...kept.events];
    this.turnOpener = kept.turnOpener;
    this.historyExhausted = kept.historyExhausted;
    this.configSeq = kept.configSeq;
    this.usageFromSeq = kept.usageFromSeq;
    // Seed before rebuild: SubagentFold needs the native root while replaying history.
    const keptSummary = { ...kept.summary, ...listed };
    this.summary = keptSummary;
    this.revisitRows = this.leftRows.get(sessionId) ?? this.warmedRows.get(sessionId);
    if (!this.fedMode) this.warmedRows.delete(sessionId);
    try {
      this.rebuild();
    } finally {
      this.revisitRows = undefined;
    }
    // Newer session_changed state wins after replay; replay needs only the root.
    this.summary = keptSummary;
    this.learnChatThread();
    // Kept while a turn ran.
    const keptMidTurn = this.turnOpen && !this.turnEndSeen;
    // Paused-queue failed turn ended (`staleRun`).
    this.turnEndSeen = false;
    this.turnOpen = this.summaryRuns(listed);
    // Unlisted yet: draws running (`tailMidTurn`) until acpmux's list or attach says.
    this.tailMidTurn =
      keptMidTurn && listed === undefined ? { sessionId, generation: this.selectionGeneration } : undefined;
    // Not a paused queue's failure. Even when `turn_started` scrolled off the kept tail so
    // `runningTurnId` is absent, ending the open turn keeps its tool calls folded until attach lands.
    if (keptMidTurn && keptTurnFinished(listed)) this.endKeptTurn(this.runningTurnId);
    this.turnOpenedSeq = undefined;
    // Only attach's `session.pending` is pending; replayed asks are history, their row marks
    // stand till attach.
    this.pendingPermission = undefined;
    this.waitingPermissions = new Map();
    this.pendingSecret = undefined;
    // Authors of queued prompts whose records fell out of the tail: acpmux's list names none.
    this.keepQueueAuthors(kept.queue);
    // `queued` records: text; acpmux list: order.
    this.queue = mergeQueue(this.queue, listed?.queue ?? kept.queue, this.queueAuthors, this.queueEdited);
    // Live records from the draw on are held (`copyLive`), even before the attach.
    if (this.lastSeq > 0) this.copyLive = new Map();
    // Metadata+opener only: shown now, the prompt would jump when the attach lands.
    if (!this.hasTranscriptTail()) {
      this.resetSessionState("incomplete kept tail");
      // Keep queued authors: the attach page may lack them too.
      this.keepQueueAuthors(kept.queue);
      return 0;
    }
    // A copy may cover past its newest record (`drawPeerCopy`): no false gap.
    return kept.peerCopy ? Math.max(this.lastSeq, kept.peerCopy.lastSeq) : this.lastSeq;
  }

  /// Kept tail stops in a turn acpmux's list says ended: drawn as is, calls show open until
  /// `turn_result` folds them (#50987). End it under a provisional summary so it draws folded; the
  /// attach fills in the rest under the real turn summary.
  private endKeptTurn(turnId?: string): void {
    let at = this.turnStartedAtMs ?? 0;
    for (const row of this.rows.values()) at = Math.max(at, row.at);
    const turnStartedAtMs = this.turnStartedAtMs;
    const id = turnId ? `summary-${turnId}` : `summary-kept-${this.turnOpenedSeq ?? this.lastSeq}`;
    this.rows.delete("typing");
    this.rows.delete(TURN_RETRY);
    this.rows.set(id, {
      id,
      version: 1,
      at,
      kind: "turnSummary",
      ...(turnStartedAtMs !== undefined && { turnStartedAtMs }),
      ...(turnId ? { turnId } : {}),
      ...this.turnTotals(at, turnStartedAtMs),
      status: "completed",
    });
    this.keptTurnEnd = { id, turnId, startedAt: turnStartedAtMs, promptAt: this.turnPromptAtMs };
  }

  /// A record lands on a tail `endKeptTurn` ended: drop the provisional end and reopen, so the
  /// record's turn_result ends it.
  private reopenKeptTurn(): void {
    const kept = this.keptTurnEnd;
    this.keptTurnEnd = undefined;
    // A reset since took the end with it.
    if (!kept || !this.rows.has(kept.id)) return;
    this.rows.delete(kept.id);
    this.turnOpen = true;
    this.turnEndSeen = false;
    this.runningTurnId = kept.turnId;
    this.turnStartedAtMs = kept.startedAt;
    this.turnPromptAtMs = kept.promptAt;
  }

  /// Keeps kept authors of teammates' queued prompts: acpmux's list names none.
  private keepQueueAuthors(queue: KeptTail["queue"]): void {
    for (const entry of queue) {
      const author = queuedAuthor(entry?.author);
      if (author && !this.queueAuthors.has(entry.id)) this.queueAuthors.set(entry.id, author);
    }
  }

  private hasTranscriptTail(): boolean {
    const openerRows = this.turnOpener && this.rows.has(`user-${this.turnOpener.seq}`) ? 1 : 0;
    return this.rows.size > openerRows;
  }

  /// `socket` is gone (closed, or `recoverStall` gave up): its traffic ends and the pane
  /// reconnects. Once per socket. `cause` (close code/reason, `stalled`, `liveness`) is counted in
  /// the wire log, so reconnect rates show in the Inspector and page log.
  private connectionEnded(socket: WebSocket, cause: string): void {
    this.endedSocket = socket;
    // Before teardown: the next client starts from it. The page's tail moves up too (close()
    // hands only the host its tail), else reconnects drew a stale tail (Leo's NIGHTLY, 2026-11-11:
    // snapped back 15 minutes).
    if (this.onLost) {
      this.carried = this.carryOver();
      this.rememberCurrentTail();
    }
    this.stopQuietWatch();
    this.cancelOlderPaging();
    this.handoff.disconnect();
    // acpmux drops attaches with the socket.
    this.offerChildren.reset(false);
    this.groupedPermissions.clear();
    this.permissions.disconnected();
    this.rejectPending();
    // Delivery unobservable: no inherited Stop.
    this.clearStop();
    this.stoppingEnded();
    this.emit("disconnected");
    if (!this.hasConnected || this.closed) return;
    // Quick drop: no reset (agent-pane-reconnect-loop.test.ts)
    this.reconnectDelay = lostRetryDelay(this.reconnectDelay, Date.now() - this.connectedAt).wait;
    if (this.onLost) {
      this.wire.lifecycle("lost", { cause, message: "asking for a fresh handshake" });
      const onLost = this.onLost;
      this.close();
      onLost();
    } else this.scheduleReconnect();
  }

  private scheduleReconnect(): void {
    if (this.reconnectTimer !== undefined || this.closed) return;
    // Hidden: waits for `showChanged`.
    if (!pageShown()) {
      this.reconnectOwed = true;
      return;
    }
    // 50-100% jitter (home-channels DaemonGate.tsx): tabs on one daemon lose it in lockstep.
    const delay = jitteredDelay(this.reconnectDelay);
    // Retry forever, waiting snapshot shown. Capped at `RECONNECT_MAX_MS`: unbounded doubling
    // reached hours after a night asleep.
    this.reconnectDelay = Math.min(this.reconnectDelay * 2, RECONNECT_MAX_MS);
    this.wire.lifecycle("reconnect scheduled", { delayMs: delay });
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = undefined;
      void this.open().catch(() => this.scheduleReconnect());
    }, delay);
  }

  /// Signed in: a waiting reconnect runs now and enrolls. Signed out: the socket's identity is gone, so it drops.
  private browserSignInChanged = (): void => {
    if (this.closed) return;
    if (browserSignInNeeded() === undefined) return this.reconnectNow();
    const socket = this.socket;
    if (socket && this.browserIdentity && !browserDeviceIsCurrent(this.browserIdentity) && this.browserDeviceReady) {
      this.browserDeviceReady = false;
      this.connectionEnded(socket, "browser signed out");
      socket.close();
    }
  };

  /// `online` or page shown: a waiting reconnect runs now, so chats catch up after sleep.
  private reconnectNow = (): void => {
    if (this.closed || this.reconnectTimer === undefined) return;
    window.clearTimeout(this.reconnectTimer);
    this.reconnectTimer = undefined;
    this.reconnectDelay = 250;
    this.wire.lifecycle("reconnect now", { message: "woke: online or shown" });
    void this.open().catch(() => this.scheduleReconnect());
  };

  private receive(raw: string, stale = false, deltas?: ChatDeltas): void {
    if (!stale) this.daemonLastFrameAt = Date.now();
    // hiddenRebuild.ts growth
    noteWireFrame();
    // Non-object frames drop like non-JSON (`null` throws at `in`); parsed once.
    const parsed = parseJsonObjectFrame(raw);
    this.wire.received(raw, parsed);
    const message = parsed as Reply | Notification | null;
    if (!message) return;
    if (!stale && this.fromDaemon(message)) this.daemonFrameAt = Date.now();
    if ("id" in message && (typeof message.id === "number" || typeof message.id === "string")) {
      if (!stale && this.daemonProbe?.id === message.id) {
        this.probeAnswered(message);
        return;
      }
      if (!stale && this.requestCheck?.id === message.id) {
        this.requestStateAnswered(message);
        return;
      }
      const request = this.pending.get(message.id);
      const busy = (message.error?.data as { reason?: unknown } | undefined)?.reason === "connection.busy";
      if (request && busy && request.retryable) {
        // Count drifted: retry later, not at once.
        request.busy += 1;
        request.sentAt = undefined;
        this.markWaiting(request);
        // A daemon refusal proves it alive: clear any held probe as its answer would.
        this.probeAnswered(message);
        this.armDaemonLiveness();
        this.emit("waiting: daemon");
        this.wire.lifecycle("busy retry", { id: message.id, tries: request.busy });
        this.budget.retryLater(message.id, request.send, busyDelay(request.busy));
        return;
      }
      this.budget.settled(message.id);
      if (!request) return;
      this.noteRequestSettled(message.id);
      this.pending.delete(message.id);
      if (request.timer) clearTimeout(request.timer);
      // Code (`validation.invalid`) and details ride along.
      if (message.error) {
        const reason = (message.error.data as { reason?: unknown } | undefined)?.reason;
        if (!stale && this.host.browserDevice && (reason === "device.revoked" || reason === "device.unauthorized")) {
          this.browserDeviceReady = false;
          invalidateBrowserDevice(this.browserIdentity, reason);
          const socket = this.socket;
          if (socket)
            queueMicrotask(() => {
              if (!this.closed && this.socket === socket) {
                this.connectionEnded(socket, String(reason));
                socket.close();
              }
            });
        }
        const data = message.error.data as
          | {
              code?: unknown;
              details?: unknown;
              reason?: unknown;
              detail?: unknown;
              errorKind?: unknown;
              recovery?: unknown;
            }
          | undefined;
        request.reject(
          Object.assign(new AcpmuxRpcError(message.error), {
            code: data?.code ?? message.error.code,
            ...(data?.details === undefined ? {} : { details: data.details }),
            // acpmux reasons (`trust.pending`).
            ...(typeof data?.reason === "string" ? { reason: data.reason } : {}),
            // acpmux's words (Enable harness).
            ...(typeof data?.detail === "string" ? { detail: data.detail } : {}),
            // Refused method (AcpmuxPaneMethods `refusal`): says what was blocked (#42460).
            ...(typeof (data as { method?: unknown } | undefined)?.method === "string"
              ? { method: (data as { method: string }).method }
              : {}),
            // `spawn.failed` etc.: kind, recovery.
            ...(typeof data?.errorKind === "string" ? { errorKind: data.errorKind } : {}),
            ...(typeof data?.recovery === "string" ? { recovery: data.recovery } : {}),
            // Trust refusal's folder.
            ...(typeof (data as { cwd?: unknown } | undefined)?.cwd === "string"
              ? { cwd: (data as { cwd: string }).cwd }
              : {}),
          }),
        );
      } else request.resolve(message.result);
      return;
    }
    // Decode deltas (failure: `deltaGap`) before the device check, so templates stay held.
    const decoded = deltas ? deltas.decode(message as Notification) : (message as Notification);
    if (decoded === undefined) return;
    if (isDeltaGap(decoded)) {
      if (!stale && this.browserMaySend()) this.deltaGap(decoded);
      return;
    }
    if (!this.browserMaySend()) return;
    const notification = decoded;
    if (notification.method === "_acpmux/peer_state_changed") {
      if (!stale && !this.closed && this.peerEvents.changed(notification.params)) {
        this.applyPeerStates();
        if (!this.snapshotHold) this.emit();
      }
      return;
    }
    // Host caught Return first: adopt its id, keeping normal RPC refusal/timeout/disconnect.
    if (notification.method === "_cmux/question_key_request") {
      const request = notification.params;
      if (isQuestionKeyRequest(request) && !this.pending.has(request.id)) {
        deliverQuestionKeyRequest(request, this.expectReply(request.id, "_acpmux/permission_respond", 30_000));
      }
      return;
    }
    // Ephemeral presence (presenceClient.ts).
    if (notification.method === "_acpmux/presence") {
      this.presence.notification(notification.params);
      return;
    }
    if (notification.method === "_acpmux/event") {
      // Offer children (offerChildren.ts).
      const params = notification.params ?? {};
      if (params.sessionId !== this.selectedSessionId && this.offerChildren.event(params)) return;
      this.observeClock(notification.params?.sessionId, notification.params?.at);
      if (params.sessionId === this.selectedSessionId) acpmuxPerf.markEvent(notification.params?.at);
      // `cmux app chat perf`: one bool idle.
      const arrived = chatPerfCapture.active && params.sessionId === this.selectedSessionId ? performance.now() : -1;
      this.apply(notification.params as EventRecord);
      if (arrived >= 0) chatPerfCapture.arrived(params.kind, arrived);
    } else if (notification.method === "session/update") {
      this.observeClock(notification.params?.sessionId, notification.params?._meta?.acpmux?.at);
      if (notification.params?.sessionId === this.selectedSessionId)
        acpmuxPerf.markEvent(notification.params?._meta?.acpmux?.at);
      const kind = String(notification.params?.update?.sessionUpdate ?? "");
      const arrived =
        chatPerfCapture.active && notification.params?.sessionId === this.selectedSessionId ? performance.now() : -1;
      this.apply({
        sessionId: notification.params?.sessionId,
        seq: Number(notification.params?._meta?.acpmux?.seq ?? 0),
        at: Number(notification.params?._meta?.acpmux?.at ?? Date.now()),
        dir: "in",
        kind,
        msg: { method: "session/update", params: { update: notification.params?.update } },
      });
      if (arrived >= 0) chatPerfCapture.arrived(kind, arrived);
    } else if (isNotification(notification, "_acpmux/session_changed")) this.sessionChanged(notification.params);
    else if (isNotification(notification, "_acpmux/permission_pending")) {
      this.asks.pending(notification.params);
      this.applyPermission(notification.params);
    } else if (notification.method === "_acpmux/lagged") this.resyncAfterLag(notification.params);
    else if (notification.method === "_acpmux/rewound") this.journalRewound(notification.params);
    // One peer's rows changed at once (its list), told once instead of row by row: the pager reads
    // them with the next follow (`SessionPager.peerRowsChanged`, `readPeerRows`).
    else if (notification.method === "_acpmux/peer_rows_changed")
      this.sessionPages.peerRowsChanged(notification.params?.afterSeq, notification.params?.listSeq);
    // The host's outbox sent a lost prompt again, or acpmux answered that resend (`awaitResent`).
    else if (notification.method === "_cmux/prompt_resend") {
      const notice = promptResendNotice(notification.params);
      if (notice) this.promptResends.get(notice.promptId)?.(notice);
    }
    // acpmux took a prompt this connection sent; it comes even when the event stream lags.
    else if (notification.method === "_acpmux/prompt_accepted") {
      const promptId = notification.params?.promptId;
      if (typeof promptId === "string") {
        actionTrace.sendAccepted(promptId);
        this.promptAccepts.get(promptId)?.(notification.params);
        this.promptShown?.(promptId);
      }
    }
    // acpmux holds a prompt this connection sent until its chat's link is back.
    else if (notification.method === "_acpmux/prompt_held") {
      const promptId = notification.params?.promptId;
      if (typeof promptId === "string") this.promptHolds.get(promptId)?.();
    }
    // A profile change may pin or free a harness's mode, which changes a new chat's start mode too.
    else if (notification.method === "_acpmux/harnesses_changed") {
      this.onHarnessesChanged?.();
      startModeChanged();
    } else if (notification.method === "catalog.changed") {
      if (!stale && !this.closed) this.onCatalogChanged?.();
    } else if (notification.method === "_acpmux/process_update")
      for (const listener of this.processListeners) listener(notification.params?.process);
    // A new chat's start mode may have changed (a config reload, the
    // `agents.defaultPermissionMode` setting): pending chats ask acpmux again (startMode.ts).
    else if (notification.method === "_acpmux/start_mode_changed") startModeChanged();
    // acpmux refused this pane's Stop, which as a notification has no answer of its own.
    else if (notification.method === "_acpmux/cancel_refused") this.stopRefused(notification.params);
    // acpmux holds this connection's Auto start for a machine being added (hub/admission.rs).
    else if (notification.method === ADMISSION_WAITING_METHOD) this.admissionWaiting(notification.params);
    // acpmux wrote the past of the chat this connection adopts, and its harness still starts.
    else if (notification.method === "_acpmux/adopt_shown") {
      if (!stale) this.adoptShown(notification.params);
    }
  }

  /// Shows "Auto is adding a machine" until `session/new` answers; the daemon decides (`scalingUp`).
  private admissionWaiting(params: unknown): void {
    const wait = this.admissionWait;
    if (!wait || wait.generation !== this.selectionGeneration || this.closed) return;
    if ((params as { scalingUp?: unknown } | undefined)?.scalingUp !== true) return;
    this.startupAdmission = { scalingUp: true };
    this.emit();
  }

  /// Answered: line replaced; failed: dropped (startSession).
  private admissionWaitEnded(wait: { generation: number }, failed: boolean): void {
    if (this.admissionWait === wait) this.admissionWait = undefined;
    if (failed && this.startupAdmission && this.startupAdmission.sessionId === undefined) {
      this.startupAdmission = undefined;
      this.emit();
    }
  }

  /// acpmux refused Stop (`_acpmux/cancel_refused`: owner-only or paired-device mode): the turn
  /// runs on, so un-stop and say why. Only for the waiting Stop's `turnId`; else a late answer.
  private stopRefused(params: any): void {
    if (typeof params?.sessionId !== "string" || params.sessionId !== this.actingSessionId) return;
    if (this.stoppingAfterSeq === undefined) return;
    if (typeof params.turnId === "string" && this.stoppedTurnId !== undefined && params.turnId !== this.stoppedTurnId)
      return;
    this.clearStop();
    this.interrupting = undefined;
    this.stoppingEnded();
    // acpmux's English goes to the log; the toast only uses reasons the pane words.
    const reason = knownRefusalText({ reason: params.reason, code: params.code });
    console.warn("agent pane: acpmux refused Stop", params.message ?? params.reason);
    this.transient(reason ? translate("queue.stopRefused", { reason }) : translate("queue.stopRefusedPlain"), "error");
  }

  /// Unrebuildable compact frame (chatDeltas.ts): a chunk rereads records past its cursor
  /// (server/chunk_deltas.rs), a row the list, one read at a time (server/session_patch.rs).
  private deltaGap(gap: DeltaGap): void {
    this.wire.lifecycle("delta gap", { ...gap });
    if (gap.gap === "chunk") {
      const sessionId = gap.sessionId ?? this.selectedSessionId;
      if (sessionId) this.resyncAfterLag({ dropped: 1, sessionIds: [sessionId] });
      return;
    }
    if (this.rowGapRead) return;
    this.rowGapRead = true;
    void this.refreshSessions()
      .then((settled) => {
        if (!settled) this.rereadSessionsLater();
      })
      .catch(() => this.rereadSessionsLater())
      .finally(() => {
        this.rowGapRead = false;
      });
  }

  /// Row-gap list read out.
  private rowGapRead = false;

  /// Daemon dropped events: fetch and merge, transcript kept. No sessionIds (older daemons)
  /// resyncs the selection.
  private resyncAfterLag(params: any): void {
    if (params?.reason === "host_hidden") return this.resyncAfterHidden(params);
    // A list reply after a `session_changed` (acpmux `send_serialized`, `list_changed`) dropped
    // nothing: the pager lays notices over pages (`SessionPager.settle`). Rereading looped ("im at
    // 100% cpu rn").
    if (params?.reason === "list_changed" && !(Number(params?.dropped) > 0)) return;
    // Peer notices may be lost: reread so a downed machine never shows connected.
    if (this.peerEvents.supported) void this.refreshPeerStatesAndEmit();
    // Lost ask notices: reread chats with open asks, after the session list.
    let sessionIdSet: Set<string> | undefined;
    if (params?.watch === true)
      void this.refreshSessions()
        .then((settled) => {
          // Unsettled: the later reread resyncs.
          if (settled) this.asks.resync(this.sessions);
          else this.rereadSessionsLater(true);
        })
        .catch(() => this.rereadSessionsLater(true));
    else if (Array.isArray(params?.sessionIds)) {
      sessionIdSet = new Set(params.sessionIds.map(String));
      this.asks.resync(this.sessions, sessionIdSet);
    }
    const sessionId = this.selectedSessionId;
    if (!sessionId) return;
    if (sessionIdSet) {
      if (!sessionIdSet.has(sessionId)) return;
    } else if (Array.isArray(params?.sessionIds) && !params.sessionIds.some((id) => String(id) === sessionId)) {
      return;
    }
    // No cursor before attach, and its page misses the drop (marker/reply order varies,
    // server/outbound.rs): owed, read from the page's end (`attach`).
    if (this.attachedGeneration !== this.selectionGeneration) {
      this.lagOwed = { sessionId, generation: this.selectionGeneration };
      return;
    }
    this.emit("resyncing");
    void this.permissions.refresh().catch(() => {});
    this.readMissedAfterLag(sessionId, this.selectionGeneration, lagCursor(params, this.lastSeq), 0);
  }

  /// The chat's journal on its machine went back to `lastSeq` (`_acpmux/rewound`: a Cloud machine
  /// back from a hard stop lost the records it had not synced yet), and its new records take the
  /// seqs of the ones this pane drew past it. The pane drops those, reads back the newest ones it
  /// kept as the machine has them, and reads the chat on from `lastSeq`. Always, even when the pane
  /// holds nothing past `lastSeq`: the journal may have gone back further and been written up to it
  /// again, so the records the pane holds at or below it may be the lost ones. While the chat's
  /// attach is out the notice is held (`rewindOwed`): the attach's page may have been read from the
  /// journal before it went back, and it is applied once that page is in (`attachWatched`).
  private journalRewound(params: any): void {
    const sessionId = this.selectedSessionId;
    const end = Number(params?.lastSeq);
    if (!sessionId || params?.sessionId !== sessionId || !Number.isSafeInteger(end) || end < 0) return;
    const generation = this.selectionGeneration;
    if (this.attachedGeneration !== generation || this.attachWatch?.sessionId === sessionId) {
      const owed = this.rewindOwed;
      const same = owed?.sessionId === sessionId && owed.generation === generation;
      this.rewindOwed = { sessionId, generation, end: same ? Math.min(owed.end, end) : end };
      return;
    }
    this.emit("resyncing");
    this.applyRewind(sessionId, generation, end);
  }

  /// The journal of `sessionId` went back to `end`: every read of it out now is from before
  /// (`rewindEpoch`), the records held past `end` go (`dropPastJournal`), and the chat is read
  /// again from the machine (`repairRewound`). `held`: what the pane held before anything of the
  /// machine's was merged in, when an attach's page already was.
  private applyRewind(
    sessionId: string,
    generation: number,
    end: number,
    held?: ReadonlyMap<number, EventRecord>,
  ): void {
    const epoch = this.noteRewind(sessionId, generation, end);
    this.dropPastJournal(sessionId, end);
    this.repairRewound(sessionId, generation, end, epoch, held ?? heldMapBySeq(this.events));
  }

  /// Counts one more time the journal of `sessionId` went back, to `end`, and answers the new
  /// count: a read asked before it drops its answer (`rewindEpoch`).
  private noteRewind(sessionId: string, generation: number, end: number): number {
    this.rewindEpoch += 1;
    this.sealedPages.dropChat(sessionId);
    this.lastRewind = { sessionId, generation, end, epoch: this.rewindEpoch };
    return this.rewindEpoch;
  }

  /// Whether a read of `sessionId` asked under `generation` and rewind count `epoch` still is the
  /// chat's: the same chat shown, and its journal has not gone back since (`rewindEpoch`).
  private readCurrent(sessionId: string, generation: number, epoch: number): boolean {
    return (
      !this.closed &&
      generation === this.selectionGeneration &&
      this.selectedSessionId === sessionId &&
      epoch === this.rewindEpoch
    );
  }

  /// The end a rewind owed to this attach repairs from (`attachWatched`): a notice held while it
  /// was out (`rewindOwed`), or a rewind the pane found itself meanwhile (a read refused as past
  /// the journal's end) after which this attach's page may hold the lost records again.
  private takeRewindOwed(sessionId: string, generation: number, askedEpoch: number): number | undefined {
    let end: number | undefined;
    const owed = this.rewindOwed;
    if (owed?.sessionId === sessionId && owed.generation === generation) {
      this.rewindOwed = undefined;
      end = owed.end;
    }
    const last = this.lastRewind;
    if (last && last.epoch > askedEpoch && last.sessionId === sessionId && last.generation === generation)
      end = Math.min(end ?? last.end, last.end);
    return end;
  }

  /// After the records past `end` went (`dropPastJournal`): the newest ones kept are read again as
  /// the machine has them (`readRewoundTailRetrying`), then everything after `end`. `held` is what
  /// the pane held before anything of the machine's was merged in (an attach's page already was).
  /// Nothing more once the journal went back again (`epoch`): that rewind's repair reads instead.
  private repairRewound(
    sessionId: string,
    generation: number,
    end: number,
    epoch: number,
    held: ReadonlyMap<number, EventRecord>,
  ): void {
    const forward = () => {
      if (this.readCurrent(sessionId, generation, epoch)) this.readMissedAfterLag(sessionId, generation, end, 0);
    };
    void this.readRewoundTailRetrying(sessionId, generation, end, epoch, held).then(forward, forward);
  }

  /// `readRewoundTail`, again after a failed read: a notice from the Mac's acpmux comes while its
  /// link to the machine is still connecting and refuses requests (`Peer::request_on`), and the
  /// read on from `end` never repairs the rewritten records at or below it. Each try compares to
  /// the same `held`, so a page merged by a failed try proves nothing. It stops when a try lands,
  /// the chat, connection or journal changes, or after `LAG_RETRY_MS`'s tries, when the rows read
  /// so far stay and the pane reads on.
  private async readRewoundTailRetrying(
    sessionId: string,
    generation: number,
    end: number,
    epoch: number,
    held: ReadonlyMap<number, EventRecord>,
  ): Promise<void> {
    const current = () => this.readCurrent(sessionId, generation, epoch);
    // ends: returns on a read, past LAG_RETRY_MS's last try, or once the read is no longer current.
    for (let attempt = 0; ; attempt++) {
      try {
        await this.readRewoundTail(sessionId, generation, end, epoch, held);
        return;
      } catch (error) {
        const delay = LAG_RETRY_MS[attempt];
        if (!current() || delay === undefined || this.socket?.readyState !== WebSocket.OPEN) {
          console.warn(`acpmux: could not read back the journal of ${sessionId} to ${end}`, error);
          return;
        }
        await new Promise((done) => setTimeout(done, delay));
        if (!current()) return;
      }
    }
  }

  /// The machine's records up to `end`, read back page by page from it, replace the ones this pane
  /// holds of those seqs: where its journal went back to may be below `end` (it wrote on before the
  /// pane learned, and `end` is where it is now), and the rows past that point were the lost ones.
  /// It stops at the first page whose oldest record is the one this pane holds (same seq, time and
  /// kind: synced before the stop), at the oldest record held, or after `REWIND_PAGES` pages, so it
  /// reads about what was rewritten, never the whole chat. A page read before the journal went
  /// back again (`epoch`) is dropped: it may hold the records that rewind lost.
  private async readRewoundTail(
    sessionId: string,
    generation: number,
    end: number,
    epoch: number,
    original: ReadonlyMap<number, EventRecord>,
  ): Promise<void> {
    let changed = false;
    for (let before = end + 1, pages = 0; pages < REWIND_PAGES && before > (this.firstSeq ?? 1); pages++) {
      const result = await this.typed("_acpmux/events", { sessionId, beforeSeq: before, limit: REWIND_PAGE });
      if (!this.readCurrent(sessionId, generation, epoch)) return;
      const page = records(result?.events);
      const oldest = page[0];
      if (!oldest) break;
      const held = original.get(oldest.seq);
      const synced = held !== undefined && held.at === oldest.at && held.kind === oldest.kind;
      // The machine's own records win over the ones this pane held of the same seqs.
      this.events = mergeEventRecords(this.events, page);
      changed = true;
      if (synced || result?.hasMore !== true) break;
      before = oldest.seq;
    }
    if (changed) this.rebuildKeepingLiveState();
  }

  /// Drops every record this pane holds of `sessionId` past `end`, where its journal ends now, and
  /// draws the chat again without them: their seqs are the next records' (`journalRewound`). The
  /// seqs read state was taken at go back with them. False: nothing was past it. The caller counts
  /// the rewind (`noteRewind`), so reads out from before it drop their answers.
  private dropPastJournal(sessionId: string, end: number): boolean {
    if (this.selectedSessionId !== sessionId) return false;
    if (this.lastSeq <= end && !this.events.some((event) => event.seq > end)) return false;
    console.warn(`acpmux: the journal of ${sessionId} went back to ${end}; the pane held through ${this.lastSeq}`);
    this.events = this.events.filter((event) => event.seq <= end);
    if (this.copyLive) for (const seq of this.copyLive.keys()) if (seq > end) this.copyLive.delete(seq);
    if (this.turnOpener && this.turnOpener.seq > end) this.turnOpener = undefined;
    for (const [key, gap] of this.gapReads) if (gap.sessionId === sessionId && gap.seq > end) this.gapReads.delete(key);
    this.configSeq = Math.min(this.configSeq, end);
    this.limitsSeq = Math.min(this.limitsSeq, end);
    this.goalSeq = Math.min(this.goalSeq, end);
    if (this.withdrawnSteerIds.size > 0) {
      this.withdrawnSteerIds.clear();
      this.withdrawnSteerVersion += 1;
    }
    // `rebuild` takes lastSeq from the records kept.
    this.rebuild();
    // Drawn now: the read on from `end` may wait behind a lag's read already out
    // (`readMissedAfterLag` runs one at a time), and the lost rows must not stay until it lands.
    this.emit("resyncing");
    return true;
  }

  /// Hidden episode (`hiddenHole`): start marks the hole; end, once shown, reads from it. Only
  /// the stream.
  private resyncAfterHidden(params: any): void {
    const sessionId = this.selectedSessionId;
    if (params?.phase === "start") {
      this.hostHidden = true;
      if (sessionId && this.attachedGeneration === this.selectionGeneration)
        this.hiddenHole ??= { sessionId, generation: this.selectionGeneration, afterSeq: this.lastSeq };
      return;
    }
    this.hostHidden = false;
    const hole = this.hiddenHole;
    this.hiddenHole = undefined;
    // Quiet watch restarts here.
    this.chatEventAt = Date.now();
    this.quietChecks = 0;
    this.armQuietWatch();
    if (!sessionId) return;
    if (this.attachedGeneration !== this.selectionGeneration) {
      this.lagOwed = { sessionId, generation: this.selectionGeneration };
      return;
    }
    const whole =
      hole?.sessionId === sessionId && hole.generation === this.selectionGeneration ? hole.afterSeq : this.lastSeq;
    this.emit("resyncing");
    this.readMissedAfterLag(sessionId, this.selectionGeneration, Math.min(whole, this.lastSeq), 0);
  }

  /// Rereads a lag's dropped events, retrying: a busy acpmux dropped chunks for good, cutting
  /// tables and bold (Leo, 2026-11-06: "iam seeing messages and formating get cut off").
  /// Tries read from the lag's cursor (`lastSeq` moves past it); stop on a landed read, a
  /// chat/connection change or `LAG_RETRY_MS`, then report.
  ///
  /// One read per chat; later lags read after, from the oldest cursor. One per lag kept the
  /// page busy (Leo, 2026-11-09: 125% CPU).
  private readMissedAfterLag(sessionId: string, generation: number, afterSeq: number, attempt: number): void {
    // Past `newerLeft`: `loadNewer` brings it.
    if (this.newerLeft && afterSeq >= this.newerLeft.after) return;
    const out = this.lagRead;
    if (attempt === 0 && out && out.sessionId === sessionId && out.generation === generation) {
      out.again = Math.min(out.again ?? Infinity, afterSeq);
      return;
    }
    if (attempt === 0) this.lagRead = { sessionId, generation, at: Date.now() };
    const read = this.lagRead;
    const settle = () => {
      if (this.lagRead !== read) return undefined;
      this.lagRead = undefined;
      return read?.again;
    };
    void this.fetchMissedEvents(sessionId, generation, afterSeq).then(
      () => {
        const again = settle();
        if (again !== undefined && !this.closed && generation === this.selectionGeneration)
          this.readMissedAfterLag(sessionId, generation, again, 0);
      },
      () => {
        if (this.closed || generation !== this.selectionGeneration) return void settle();
        const delay = LAG_RETRY_MS[attempt];
        if (delay === undefined || this.socket?.readyState !== WebSocket.OPEN) {
          // Lags heard while this read was out are owed with it.
          afterSeq = Math.min(afterSeq, settle() ?? Infinity);
          // Given up on an open socket: reread on machine/row return (`retryOwedLagRead`) or with a
          // reconnect's attach (`wholeSeq`).
          if (this.socket?.readyState === WebSocket.OPEN) {
            const owed = this.lagReadOwed;
            const same = owed?.sessionId === sessionId && owed.generation === generation;
            this.lagReadOwed = { sessionId, generation, afterSeq: same ? Math.min(owed.afterSeq, afterSeq) : afterSeq };
          }
          this.emit(this.socket?.readyState === WebSocket.OPEN ? "failed" : "disconnected");
          return;
        }
        setTimeout(() => {
          // Reset or newer read took the lag read.
          if (!this.closed && generation === this.selectionGeneration && this.lagRead === read)
            this.readMissedAfterLag(sessionId, generation, afterSeq, attempt + 1);
        }, delay);
      },
    );
  }

  /// On `applyPeerStates`/`sessionChanged`: retry a lag read that gave up on an open socket, once.
  private retryOwedLagRead(): void {
    const owed = this.lagReadOwed;
    if (!owed) return;
    if (this.closed || owed.generation !== this.selectionGeneration || owed.sessionId !== this.selectedSessionId) {
      this.lagReadOwed = undefined;
      return;
    }
    if (this.socket?.readyState !== WebSocket.OPEN || this.attachedGeneration !== this.selectionGeneration) return;
    this.lagReadOwed = undefined;
    this.readMissedAfterLag(owed.sessionId, owed.generation, owed.afterSeq, 0);
  }

  /// `checkStall` runs once per position and cause.
  private readonly stallChecked = new Set<string>();
  /// Already `connectionEnded`: late close no-ops.
  private endedSocket?: WebSocket;
  /// Stall check for a Stop past `stopMs`.
  private stopStallTimer?: ReturnType<typeof setTimeout>;
  /// Stop check due while hidden (`checkStall` skips it); runs on `showChanged`.
  private stopStallOwed?: string;
  /// A slow send or a Stop that didn't end the turn: if acpmux holds a transcript record past the
  /// pane's last, written a while ago, the stream stopped on an open socket (acpmux replaced under
  /// the bridge, #32859). Log it (stallLog.ts) and reconnect (`recoverStall`) so the attach draws the
  /// echoes and turn end. Raw harness lines never stream, so only transcript seqs count. Hidden pages
  /// skip; once per position and cause. `quietCheck`/`wake` ask too; `done(true)` on reconnect.
  private checkStall(sessionId: string, cause: StallCause = "send", done?: (missed: boolean) => void): void {
    if (this.closed || this.selectedSessionId !== sessionId || !pageShown()) return;
    // `hostHidden`: host omits the stream, so a missing record isn't a stall; the page may read shown
    // first, and a reconnect would start hidden again.
    if (this.hostHidden) return done?.(false);
    // A chat drawn from the row store: its attach is the hold, which streams no transcript record
    // (rows/holdKinds.ts), so `lastSeq` stays where the attach left it and every record the turn
    // writes reads as missed. Reconnecting rebuilt the whole chat, again each quiet check, show or
    // slow send (Leo, 2026-11-30: "keeps bouncing reloading the entire stack ovf
    // messages above"). The store's own sub says when it ends (`chatRows.fell`).
    if (this.chatRows.holds(sessionId)) return done?.(false);
    const paneSeq = this.lastSeq;
    if (cause === "send" || cause === "stop") {
      const key = `${sessionId} ${paneSeq} ${cause}`;
      if (this.stallChecked.has(key)) return;
      this.stallChecked.add(key);
    }
    const socket = this.socket;
    const generation = this.selectionGeneration;
    const connection = socket?.readyState === WebSocket.OPEN ? "open" : "not open";
    const asked = Date.now();
    // acpmux left this chat's stream out while the page was hidden (`quietHidden`, server/delivery.rs).
    // On a show `wake` asks before `syncView`'s `_acpmux/view`, whose `_acpmux/lagged {reason: "hidden"}`
    // reads the hole: the records left out read as missed, written long ago, and the pane reconnected
    // and rebuilt the chat on every show. Held at ask or answer: read the hole. Only a wake or quiet check
    // reads it: a Stop or send that did not end is a stall the hole does not explain, and reconnects as before.
    const readsHole = cause === "wake" || cause === "quiet";
    const quietHole = () => {
      if (!readsHole) return undefined;
      const hole = this.quietHiddenHole;
      return hole?.sessionId === sessionId && hole.generation === generation ? hole.afterSeq : undefined;
    };
    const holeAtAsk = quietHole();
    void this.typed(
      "_acpmux/events",
      // In order: queued records aren't read as missed.
      { sessionId, afterSeq: paneSeq, limit: 1, kinds: ["transcript"], inOrder: true },
      STALL_CHECK_MS,
    ).then(
      (result) => {
        const newer = records(result?.events)[0];
        // Came live meanwhile: just a slow read.
        if (newer && this.lastSeq >= newer.seq) return done?.(false);
        // Age at ask, so slow answers fake no miss.
        const line = stallLine(sessionId, paneSeq, newer, asked, connection, cause);
        if (!line) return done?.(false);
        // A lag read is out or retrying (`readMissedAfterLag`, ~16 s): the record is its to draw.
        // Reconnecting rebuilt the chat (new client, transcript, scroll reset), often on `wake`.
        const lag = this.lagRead;
        if (lag?.sessionId === sessionId && lag.generation === generation && asked - lag.at < LAG_READ_HOLDS_STALL_MS)
          return done?.(false);
        // Owed lag read, socket open: acpmux just answered, so reread here, no rebuild.
        const owed = this.lagReadOwed;
        if (owed?.sessionId === sessionId && owed.generation === generation && this.socket === socket) {
          this.lagReadOwed = undefined;
          this.readMissedAfterLag(sessionId, generation, owed.afterSeq, 0);
          return done?.(false);
        }
        const hole = holeAtAsk ?? quietHole();
        if (hole !== undefined) {
          this.wire.lifecycle("hidden hole read", {
            sessionId,
            afterSeq: hole,
            message: "the stream acpmux left out while hidden",
          });
          this.readMissedAfterLag(sessionId, generation, Math.min(hole, paneSeq), 0);
          return done?.(false);
        }
        console.error(line);
        this.recoverStall(socket, sessionId, generation, cause);
        done?.(true);
      },
      (error: unknown) => {
        console.error(
          `agent pane stall check: session ${sessionId}: acpmux did not answer its events after seq ${paneSeq}: ${String((error as { code?: unknown } | null)?.code ?? error)}; connection ${connection}`,
        );
        // Unanswered: `armDaemonLiveness` decides.
        done?.(false);
      },
    );
  }

  /// Stop past `stallTiming.stopMs`: the stall check reads if the end was missed. If not, the
  /// unanswered `session/cancel` likely never reached acpmux: resend it so acpmux's bound
  /// (re-cancel 10 s, end 15 s) ends the turn; a second click is deduplicated.
  private checkStopStall(sessionId: string): void {
    const stopFrom = this.stoppingAfterSeq;
    this.checkStall(sessionId, "stop", (missed) => {
      if (missed || this.stoppingAfterSeq !== stopFrom || !this.workingNow()) return;
      if (this.selectedSessionId !== sessionId) return;
      const socket = this.socket;
      if (this.closed || socket?.readyState !== WebSocket.OPEN) return;
      const text = JSON.stringify({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
      this.wire.lifecycle("stop again", { sessionId, message: "the turn still runs after Stop; cancelling again" });
      this.wire.sent(text, "session/cancel");
      try {
        socket.send(text);
      } catch {
        // The socket went: its close takes the lost path, which ends Stop.
      }
    });
  }

  /// Socket proven dead for the chat: reconnect, unless the pane moved on (chat, socket, closed).
  private recoverStall(socket: WebSocket | undefined, sessionId: string, generation: number, cause: StallCause): void {
    if (!socket || this.closed || this.socket !== socket || this.endedSocket === socket) return;
    if (this.selectedSessionId !== sessionId || generation !== this.selectionGeneration) return;
    if (socket.readyState !== WebSocket.OPEN) return;
    // An open already catches up; no lost path before the first.
    if (this.opening || !this.hasConnected) return;
    // A waiting send gets the lost answer: acpmux-taken prompts resend by promptId (lostPrompt.ts).
    this.wire.lifecycle("stalled", { sessionId, message: "the chat's events stopped; connecting again" });
    this.connectionEnded(socket, `stalled ${cause}`);
    try {
      socket.close();
    } catch {
      // Already closing: the pane has left it either way.
    }
  }

  /// Own cursor (live events move lastSeq). Live state survives; lags replay onto it.
  private async fetchMissedEvents(
    sessionId: string,
    generation: number,
    afterSeq: number,
    replayLiveState = true,
  ): Promise<void> {
    const key = ++this.gapReadKeys;
    let rewound = false;
    // Rewind count at ask (`rewindEpoch`): a pre-rewind answer is dropped and re-asked.
    let epoch = this.rewindEpoch;
    // Hole stays at `afterSeq` until all reads land; partial failure draws none.
    this.gapReads.set(key, { sessionId, seq: afterSeq });
    // Draw once after all reads: per-read draws swapped rows and replayed live state onto stale
    // records (hours-old Thinking clock).
    const missed: EventRecord[] = [];
    // ends: continued pages advance the cursor; a final or window-cut page breaks; more with no progress throws.
    for (let cursor = afterSeq; ;) {
      this.gapReads.set(key, { sessionId, seq: cursor });
      let result: any;
      try {
        result = await this.typed("_acpmux/events", {
          sessionId,
          afterSeq: cursor,
          limit: BRIDGE_MAX_SEQS,
        });
      } catch (error) {
        // Refused because the cursor is past the chat's journal: its machine went back to a
        // shorter log (a hard stop before it synced), so what this pane holds past that end goes
        // and the read starts there. Once: a journal that keeps going back fails the read.
        const end = journalEndOf(error);
        if (end === undefined || end >= cursor || rewound) throw error;
        if (!this.readCurrent(sessionId, generation, epoch)) return;
        rewound = true;
        epoch = this.noteRewind(sessionId, generation, end);
        this.dropPastJournal(sessionId, end);
        await this.readRewoundTailRetrying(sessionId, generation, end, epoch, heldMapBySeq(this.events));
        // Gone back again meanwhile: that rewind's repair reads the chat on from its end.
        if (!this.readCurrent(sessionId, generation, epoch)) return;
        afterSeq = Math.min(afterSeq, end);
        cursor = end;
        continue;
      }
      if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return;
      if (epoch !== this.rewindEpoch) {
        // Rewound while out: a hole at or below the new end is re-read; past it, the rewind's
        // repair reads on (`dropPastJournal`).
        if (!this.gapReads.has(key)) return;
        epoch = this.rewindEpoch;
        continue;
      }
      // With `newerLeft`, take only the window; the rest comes via `loadNewer`.
      const window = this.newerLeft?.after;
      const read = records(result?.events);
      const taken = window === undefined ? read : read.filter((event) => event.seq <= window);
      for (const event of taken) missed.push(event);
      if (result?.hasMore !== true || taken.length < read.length) break;
      const next = taken.length === 0 ? cursor : Math.max(...taken.map((event) => event.seq));
      // hasMore with nothing past the cursor would loop: fail it, so `gapReads` keeps the hole, no
      // `resynced`, and the caller's bounded retry rereads.
      if (next <= cursor) {
        this.wire.lifecycle("gap read stalled", { sessionId, afterSeq: cursor, newestSeq: next });
        // l10n-allow: daemon bug; never shown.
        throw new StalledReadError(`gap read: a page after ${cursor} said more but held nothing past it`);
      }
      cursor = next;
    }
    mergeIntoHeld(this.events, missed);
    if (missed.length) acpmuxPerf.recordsTaken("read", missed.length, missed.at(-1)!.seq);
    this.sawPrompts(missed);
    // Refold from the hole (`changedFrom`).
    this.rebuildKeepingLiveState(replayLiveState ? afterSeq : undefined, afterSeq + 1);
    // Also clears older failed reads starting at or past `afterSeq`.
    for (const [other, gap] of this.gapReads)
      if (other === key || (gap.sessionId === sessionId && gap.seq >= afterSeq)) this.gapReads.delete(other);
    this.emit("resynced");
  }

  /// NEXT workspaces for a browser sidebar (`_acpmux/browser_workspaces`); newer reads win,
  /// failure shows unavailable.
  async refreshBrowserWorkspaces(): Promise<void> {
    if (!this.host.browserDevice || !this.browserDeviceReady) return;
    const read = ++this.workspaceRead;
    try {
      const result = (await this.request("_acpmux/browser_workspaces", {})) as BrowserWorkspaces;
      if (read !== this.workspaceRead) return;
      this.browserWorkspaces = result;
    } catch {
      if (read !== this.workspaceRead) return;
      this.browserWorkspaces = { available: false, workspaces: [] };
    }
    this.emit();
  }

  /// Reread (lagged session_changed, missing chat): changes since the cursor, else the first page.
  /// Newer selections win. True if this read set the list.
  private async refreshSessions(firstRead = this.sessionPages.first()): Promise<boolean> {
    const generation = this.selectionGeneration;
    const first = await firstRead;
    // A newer reread started meanwhile; it sets the list.
    if (!first) return false;
    // Newer changes win.
    this.sessions = this.sessionPages.settle(first.sessions);
    this.sessionPages.done(first.run);
    this.listedSessions = true;
    void this.refreshBrowserWorkspaces();
    this.recheckSenders(this.sessions);
    this.learnChatThread();
    // Started tasks' chats the open drew early (#55175) take status and tool-call attach from this list.
    for (const child of new Set(this.offerChildIds())) this.childChanged(child);
    // Wants all chats: reread later pages.
    if (allSessionsWanted()) this.readAllSessions();
    const shown = this.selectedSessionId;
    // Shown chat not in held rows: ask it alone first.
    if (shown !== undefined && !this.sessions.some((session) => session.sessionId === shown)) await this.listOne(shown);
    const missing =
      this.selectedSessionId !== undefined &&
      !this.sessions.some((session) => session.sessionId === this.selectedSessionId);
    if (missing && generation === this.selectionGeneration) this.selectFallbackSession("session changed");
    else if (!this.reopenMissing()) this.emit("session changed");
    // Hidden read re-enabled the watch.
    if (!pageShown()) this.pauseListWhileHidden();
    return true;
  }

  /// Early attach's row (`askEarly`) when it beats the list for this chat and machine: the open
  /// skips the list. Busy acpmux paces it (hub/list_guard.rs, up to 15 s): cold opens waited 3-30 s
  /// on a sub-second attach (Leo, 2026-10-30: "Why did it take 30 seconds to load your chat").
  /// List settles after (`listAfterOpen`). Undefined: list first or attach failed/mismatched.
  /// Remote wires wait for the list (`tab`).
  private async attachedBeforeList(early: EarlyAttach, listRead: Promise<unknown>): Promise<Session | undefined> {
    if (!this.localOrigin) return undefined;
    const listed = listRead.then(ignore, ignore);
    return Promise.race([
      listed,
      early.sent.attaching.then(
        (result) => attachedLocalRow(result, early.sessionId) ?? listed,
        () => listed,
      ),
    ]);
  }

  /// The list skipped by `attachedBeforeList`: read fully and laid over changes; retried on failure.
  private async listAfterOpen(listRead: ReturnType<SessionPager<Session>["first"]>): Promise<void> {
    await this.refreshSessions(listRead).catch(() => this.rereadSessionsLater());
  }

  /// Tab's chat isn't listed: say why (chatUnavailable.ts) until listed or deselected.
  private noteMissing(sessionId: string | undefined): void {
    if (sessionId === undefined) return;
    if (this.missingSession !== sessionId) {
      this.missingSince = Date.now();
      this.missingAmbiguous = false;
      // The chat's machine: from its summary here, else kept by page or host.
      const shown = this.summary?.sessionId === sessionId ? this.summary?.peer : undefined;
      this.missingPeer = typeof shown === "string" && shown ? shown : keptPeer(sessionId);
      // `HOST/NAME` chip: the machine it names.
      const machine = this.missingPeer === undefined ? namedMachine(sessionId) : undefined;
      this.missingPeerNamed = machine !== undefined;
      if (machine !== undefined) this.missingPeer = machine;
    }
    this.missingSession = sessionId;
  }

  /// Missing tab id no listed chat has (chip before acpmux named it): ask the resolver once; its
  /// chat opens and the tab rebinds (`reopenMissing`). Unnamed stays missing.
  private resolveMissing(missing: string): void {
    if (this.missingResolved?.asked === missing || this.closed) return;
    const asked: { asked: string; session?: string; done: boolean } = { asked: missing, done: false };
    this.missingResolved = asked;
    void this.resolveSession(missing)
      .catch(() => null)
      .then(async (reply) => {
        const target = resolvedTarget(reply);
        asked.done = true;
        if (this.closed || this.missingSession !== missing || this.selectedSessionId !== undefined) return;
        if (target) {
          asked.session = target.sessionId;
          // Resolver card = row; no list read.
          const row = resolvedRow(reply, target.sessionId);
          if (row && !this.sessions.some((session) => session.sessionId === target.sessionId))
            this.sessions = withSession(this.sessions, row);
          if (this.reopenMissing()) return;
        }
        if (!this.closed && !this.snapshotHold) this.emit();
      });
  }

  /// The missing chat is listed again: open it; true if so. A failed open leaves it missing, so
  /// the next listing or Reconnect retries.
  private reopenMissing(): boolean {
    const missing = this.missingSession;
    if (this.selectedSessionId !== undefined || missing === undefined || this.closed || this.openRefusal) return false;
    // Chat named by the id (`chatNamedBy`).
    const named = chatNamedBy(missing, this.sessions);
    this.missingAmbiguous = named.ambiguous;
    const resolved = this.missingResolved?.asked === missing ? this.missingResolved.session : undefined;
    const target = named.session ?? resolved ?? missing;
    if (!this.sessions.some((session) => session.sessionId === target)) return false;
    const [reason, since, peer, ambiguous] = [
      this.missingReason,
      this.missingSince,
      this.missingPeer,
      this.missingAmbiguous,
    ];
    const opening = this.select(target);
    // By name: host rebinds tab on open.
    if (target !== missing)
      void opening.then(
        (opened) => {
          if (opened !== target || this.selectedSessionId !== target) return;
          this.rebound = target;
          this.onAdopted?.(target);
        },
        () => undefined,
      );
    // select() bumps generation before awaiting: a newer selection owns this failure.
    const generation = this.selectionGeneration;
    void opening.catch(() => {
      if (this.closed || generation !== this.selectionGeneration || this.selectedSessionId !== target) return;
      this.wire.lifecycle("reopen failed", { sessionId: target });
      this.selectedSessionId = undefined;
      this.selectionGeneration += 1;
      this.resetSessionState("reopen failed");
      [this.missingSession, this.missingReason, this.missingSince, this.missingPeer, this.missingAmbiguous] = [
        missing,
        reason,
        since,
        peer,
        ambiguous,
      ];
      this.emit("session changed");
      void this.refreshPeers()
        .catch(() => undefined)
        .then(() => {
          if (!this.closed && !this.snapshotHold) this.emit();
        });
    });
    return true;
  }

  /// Why the tab's chat is absent; "offline" only after acpmux's first attempts fail.
  private unavailableNow(): ChatUnavailable | undefined {
    if (this.selectedSessionId !== undefined || this.missingSession === undefined) return undefined;
    const unavailable = chatUnavailable({
      ...(this.missingPeer !== undefined ? { peer: this.missingPeer } : {}),
      peers: this.peerStatus,
      links: this.peerLinks,
      waitedMs: Date.now() - this.missingSince,
      seenListed: this.missingReason === "leftListWhileShown",
      ambiguousName: this.missingAmbiguous,
      peerNamed: this.missingPeerNamed,
      resolvedNone:
        this.missingResolved?.asked === this.missingSession &&
        this.missingResolved.done &&
        this.missingResolved.session === undefined,
    });
    if (unavailable.reason === "connecting" && this.missingRecheck === undefined && !this.closed)
      this.missingRecheck = setTimeout(() => {
        this.missingRecheck = undefined;
        if (this.closed) return;
        void this.refreshPeers()
          .catch(() => undefined)
          .then(() => {
            if (!this.closed && !this.snapshotHold) this.emit();
          });
      }, MISSING_RECHECK_MS);
    return unavailable;
  }

  /// Reconnect: reconnect a down machine (`_acpmux/peer_reconnect`, skipping up to a minute of
  /// backoff), reread machines and chats, open the chat if listed.
  async recheckMissing(): Promise<void> {
    const missing = this.missingSession;
    if (missing === undefined || this.selectedSessionId !== undefined) return;
    this.openRefusal = undefined;
    const [peer, generation] = [this.missingPeer, this.selectionGeneration];
    if (peer !== undefined && this.peerConnected[peer] === false) {
      await this.reconnectPeer(peer).catch(() => undefined);
      // Selection changed: not this press's.
      if (
        this.closed ||
        this.missingSession !== missing ||
        this.selectionGeneration !== generation ||
        this.selectedSessionId !== undefined
      )
        return;
    }
    await this.refreshPeers().catch(() => undefined);
    await this.refreshSessions().catch(() => undefined);
    // Alone (`listOne`), not every page.
    if (this.missingSession === missing && this.selectedSessionId === undefined)
      await this.listOne(missing).catch(() => false);
    // Listed, not open: open.
    if (this.reopenMissing()) return;
    // Resolver found nothing: ask again.
    if (this.missingSession === missing && this.missingResolved?.done && this.missingResolved.session === undefined) {
      this.missingResolved = undefined;
      if (!this.missingAmbiguous) this.resolveMissing(missing);
    }
    if (!this.closed && !this.snapshotHold) this.emit();
  }

  /// Session gone: bound tabs say so; others show the newest left.
  private selectFallbackSession(reason: string): void {
    if (this.host.sessionMustExist) {
      this.noteMissing(this.selectedSessionId);
      this.missingReason = "leftListWhileShown";
    }
    const purging =
      this.selectedSessionId !== undefined &&
      (this.purgingSessionId === this.selectedSessionId || this.purgedSessionId === this.selectedSessionId);
    if (purging) this.purgedSessionId = undefined;
    const from = this.selectedSessionId;
    // Tab's remote chat left the list (not our delete): keep its frame for the hold, so an instant
    // relist reopens on it (`shownRowsToKeep`); else say gone when it ends. Local: gone at once.
    const brief =
      this.host.sessionMustExist &&
      !purging &&
      !!this.drawn?.rows.length &&
      from !== undefined &&
      this.drawn.peer !== undefined;
    // Held tail for a reopen during the hold (`select`), page-only (a purge cleared the cache).
    // All rows: a KEPT_EVENTS cut would drop older ones on relist.
    const tail = brief ? this.currentTail(true) : undefined;
    this.leftTail = from !== undefined && tail ? { sessionId: from, tail } : undefined;
    // Only its saved tail shown (machine still connecting): keep it under the why (`drawMissingTail`).
    const keptOnly =
      this.host.sessionMustExist &&
      !purging &&
      from !== undefined &&
      this.drewKeptTail &&
      this.attachedGeneration !== this.selectionGeneration;
    this.selectedSessionId = this.host.sessionMustExist || purging ? undefined : this.sessions[0]?.sessionId;
    if (this.selectedSessionId) this.markSeen(this.selectedSessionId);
    const generation = ++this.selectionGeneration;
    this.fallback = from ? { from, generation } : undefined;
    const hold = this.selectedSessionId || brief ? this.holdSnapshots(SWITCH_HOLD_MS) : undefined;
    // Tail lives for the hold only; dropped when it ends.
    const left = this.leftTail;
    if (left && hold !== undefined)
      void this.snapshotHold?.released.then(() => {
        if (this.leftTail === left) this.leftTail = undefined;
      });
    this.resetSessionState(reason);
    if (keptOnly && this.selectedSessionId === undefined) this.drawMissingTail(from);
    this.emit(reason);
    // Gone while shown: reread machines.
    if (this.host.sessionMustExist && this.selectedSessionId === undefined && this.missingSession !== undefined)
      void this.refreshPeers().catch(() => undefined);
    if (this.selectedSessionId)
      void this.attach(this.selectedSessionId, generation)
        .catch(() => undefined)
        .finally(() => {
          if (hold !== undefined) this.releaseSnapshots(hold);
        });
  }

  /// One chat missing from held rows: ask `_acpmux/resolve` and hold its card. True if listed.
  /// With the whole list held, nothing to ask.
  private async listOne(sessionId: string): Promise<boolean> {
    const listed = () =>
      this.sessions.some((session) => session.sessionId === sessionId) ||
      chatNamedBy(sessionId, this.sessions).session !== undefined;
    if (listed()) return true;
    if (this.sessionPages.holdsAll || this.closed) return false;
    const row = resolvedRow(await this.resolveSession(sessionId).catch(() => undefined), sessionId);
    if (this.closed || !row) return listed();
    if (!listed()) this.sessions = withSession(this.sessions, row);
    return true;
  }

  /// Something wants every chat (`wantAllSessions`): read later pages once, then follow. acpmux
  /// owns `unread` (cx-n8ou).
  private readAllSessions(): void {
    if (this.closed || this.replayMode || this.fedMode || !this.listedSessions) return;
    if (this.laterRead) {
      this.laterAgain = true;
      return;
    }
    if (this.sessionPages.holdsAll) return;
    this.laterRead = this.sessionPages
      .later(() => this.sessions, this.addSessions)
      .then(
        (whole) => {
          if (!whole || this.closed) return;
          const ordered = inNewestOrder(this.sessions);
          if (ordered === this.sessions) return;
          this.sessions = ordered;
          this.emit("session changed");
        },
        () => this.rereadSessionsLater(),
      )
      .finally(() => {
        this.laterRead = undefined;
        if (!this.laterAgain) return;
        this.laterAgain = false;
        this.readAllSessions();
      });
  }

  /// Peer rows owed (`SessionPager.peerRowsChanged`): one follow read per batch run; retried.
  private readPeerRows(): void {
    if (this.closed || this.peerRowsRead) return;
    this.peerRowsRead = setTimeout(() => {
      this.peerRowsRead = undefined;
      if (!this.closed) void this.refreshSessions().catch(() => this.rereadSessionsLater());
    }, 0);
  }

  /// An incomplete list is reread once, shortly. `resyncAsks`: after a watch lag, reread Needs you's asks too.
  private rereadSessionsLater(resyncAsks = false): void {
    if (resyncAsks) this.sessionRereadResyncsAsks = true;
    if (this.closed || this.sessionReread) return;
    this.sessionReread = setTimeout(() => {
      this.sessionReread = undefined;
      const resync = this.sessionRereadResyncsAsks;
      this.sessionRereadResyncsAsks = false;
      if (!this.closed)
        void this.refreshSessions()
          .then((settled) => {
            if (settled && resync) this.asks.resync(this.sessions);
          })
          .catch(() => undefined);
    }, SESSION_REREAD_MS);
  }

  /// Hidden: list watch off (`_acpmux/watch {enabled:false}`, SessionPager.pause); every busy chat
  /// cost each hidden page frames many times a second. Attached chat still streams. Not while
  /// reopening or drawing offer chats. `refreshSessions` on show resumes from the frozen cursor.
  private pauseListWhileHidden(): void {
    if (pageShown() || this.closed || this.opening) return;
    if (this.socket?.readyState !== WebSocket.OPEN || !this.listedSessions) return;
    if (this.selectedSessionId === undefined || this.attachedGeneration !== this.selectionGeneration) return;
    if (this.missingSession !== undefined || this.offerChildIds().length > 0) return;
    if (!this.sessionPages.pause()) return;
    this.listPausedWhileHidden = true;
    this.listChangedWhileHidden = true;
  }

  /// Delay before dropping speculative off-chat caches on hide so quick tab switches do not
  /// trigger full-page `_acpmux/events` re-fetch storms when switching back.
  private static readonly HIDDEN_TRIM_DELAY_MS = 30_000;
  private hiddenTrimTimer?: ReturnType<typeof setTimeout>;

  private cancelHiddenTrim(): void {
    if (this.hiddenTrimTimer !== undefined) {
      clearTimeout(this.hiddenTrimTimer);
      this.hiddenTrimTimer = undefined;
    }
  }

  /// Pauses speculative off-chat work immediately on hide and releases V8 caches once the tab
  /// remains hidden past `HIDDEN_TRIM_DELAY_MS`, keeping the active chat untouched.
  private trimHiddenMemory(): void {
    if (this.warmIdle) {
      this.warmIdle();
      this.warmIdle = undefined;
    }
    if (this.readAheadTimer !== undefined) {
      clearTimeout(this.readAheadTimer);
      this.readAheadTimer = undefined;
      this.readAheadOwed = true;
    }
    this.readAheadQueue = [];
    if (this.hiddenTrimTimer !== undefined) return;
    this.hiddenTrimTimer = setTimeout(() => {
      this.hiddenTrimTimer = undefined;
      if (this.closed || pageShown()) return;
      this.warmedRows.clear();
      this.warmedTails.clear();
      this.leftRows.clear();
      this.turnPreviewCache = undefined;
      this.sealedPages.trimTo(HIDDEN_SEALED_PAGES_MAX_BYTES, this.selectedSessionId);
      trimTailCacheForHidden(this.selectedSessionId);
      trimTurnRenderCacheForHidden();
      trimWholeParsesForHidden();
      trimReplyImageCacheForHidden();
      trimTextLinksCacheForHidden();
      trimReplyFoldersCacheForHidden();
      trimTurnCheckpointsForHidden(this.selectedSessionId);
    }, AcpmuxDirectClient.HIDDEN_TRIM_DELAY_MS);
  }

  private addSessions = (more: Session[]): void => {
    this.sessions = [...this.sessions, ...more];
    this.recheckSenders(more);
    this.learnChatThread();
    if (!this.opening) this.emit("session changed");
  };

  /// Page hidden/shown: acpmux leaves unseen turn ends unread; showing is seeing.
  private showChanged = (): void => {
    if (!pageShown()) {
      // Cancel the hidden fallback timer, so no callback fires while another page renders.
      if (this.hiddenDraw !== undefined) {
        clearTimeout(this.hiddenDraw);
        this.hiddenDraw = undefined;
      }
      this.pauseListWhileHidden();
      this.trimHiddenMemory();
    } else {
      this.cancelHiddenTrim();
    }
    if (this.listPausedWhileHidden && pageShown() && !this.closed) {
      this.listPausedWhileHidden = false;
      // Also carried by the paused watch.
      if (this.peerEvents.supported) void this.refreshPeerStatesAndEmit();
      this.onHarnessesChanged?.();
      startModeChanged();
    }
    if (this.listChangedWhileHidden && pageShown() && !this.closed) {
      this.listChangedWhileHidden = false;
      // Hidden notices weren't reduced: refresh once on show. An owed read ahead waits for it, else
      // it reads the stale list (clear `this.readAheadOwed` now so line below does not schedule twice).
      const readAheadOwed = this.readAheadOwed;
      this.readAheadOwed = false;
      void this.refreshSessions().then(
        () => {
          if (readAheadOwed && !this.closed) this.scheduleReadAhead(READ_AHEAD_DELAY_MS);
        },
        () => this.rereadSessionsLater(),
      );
      this.emitInFrame("session changed");
    }
    if (this.closed) return;
    if (pageShown()) this.wake();
    if (pageShown() && this.readAheadOwed) {
      this.readAheadOwed = false;
      this.scheduleReadAhead(READ_AHEAD_DELAY_MS);
    }
    // Publish hidden changes in `visibilitychange` (discrete, urgent), not a frame callback, whose
    // render paints a frame late: the page jumped 254 px (bench workspace_switch.idle).
    if (pageShown() && this.hiddenEmit !== undefined && !this.closed) {
      const connection = this.hiddenEmit;
      this.hiddenEmit = undefined;
      this.frameSnapshot = undefined;
      this.emit(connection);
    }
    // Showing is the reader's move.
    if (pageShown()) pageAttention()?.touch();
    const sessionId = this.selectedSessionId;
    if (!sessionId) return;
    this.syncView();
    if (!pageShown()) return;
    this.markSeen(sessionId);
    const owed = this.stopStallOwed;
    this.stopStallOwed = undefined;
    if (owed === sessionId && this.stoppingAfterSeq !== undefined && this.workingNow()) this.checkStopStall(sessionId);
  };

  private stopAttention?: () => void;
  private stopVisibility?: () => void;
  /// Reader away/back by hand (attention.ts): away leaves turn ends unread; back places "New since you looked".
  private attentionChanged = (): void => {
    const sessionId = this.selectedSessionId;
    if (this.closed || !sessionId || !pageShown()) return;
    this.syncView();
    // Return to the shown chat: no "New since you looked" (`noteUnreadSide`).
    if (readerHere()) this.markSeen(sessionId, true);
  };

  private cameOnline = (): void => {
    if (this.closed) return;
    if (!pageShown()) return this.reconnectNow();
    this.wake();
  };

  /// Shown or online: run owed reconnects, ask once for missed records (streams can stall on an
  /// open socket; idle chats aren't watched), restart the quiet watch.
  private wake(): void {
    const now = Date.now();
    if (this.socket?.readyState !== WebSocket.OPEN || this.endedSocket === this.socket) {
      // A reconnect that is waiting runs now (`reconnectNow`).
      if (this.reconnectTimer !== undefined) {
        this.reconnectOwed = false;
        return this.reconnectNow();
      }
      if (!this.hasConnected || this.opening) return;
      this.reconnectOwed = false;
      this.reconnectDelay = 250;
      if (this.reconnectTimer !== undefined) window.clearTimeout(this.reconnectTimer);
      this.reconnectTimer = undefined;
      this.scheduleReconnect();
      return;
    }
    this.quietChecks = 0;
    this.armQuietWatch();
    const sessionId = this.selectedSessionId;
    if (!sessionId || this.opening || !this.hasConnected) return;
    if (this.attachedGeneration !== this.selectionGeneration) return;
    // Too recent: nothing to ask.
    if (now - this.chatEventAt < stallTiming.graceMs || now - this.wokeAt < stallTiming.graceMs) return;
    this.wokeAt = now;
    this.checkStall(sessionId, "wake");
  }

  /// Arms the shown chat's quiet timer while it works. Idle chats arm none: it was the last wakeup
  /// after a switch (CMUX-571, bench/chat-switch.bench.ts). Armed by `apply`, list changes, wake.
  private armQuietWatch(): void {
    if (this.quietTimer !== undefined || this.closed || !this.hasConnected || !this.workingNow()) return;
    if (this.quietChecks >= stallTiming.quietChecks) return;
    const due = this.chatEventAt + quietDelay(this.quietChecks);
    this.quietTimer = setTimeout(
      () => {
        this.quietTimer = undefined;
        this.quietCheck();
      },
      Math.max(0, due - Date.now()),
    );
  }

  private stopQuietWatch(): void {
    if (this.quietTimer !== undefined) clearTimeout(this.quietTimer);
    this.quietTimer = undefined;
  }

  /// Armed while working, stopped at rest: no timer after a turn ends.
  private followQuietWatch(): void {
    if (this.workingNow()) this.armQuietWatch();
    else this.stopQuietWatch();
  }

  /// Working chat quiet for `quietDelay`: ask for the next transcript record (`checkStall`). Found:
  /// stream stalled on an open socket (Leo, 2026-11-08: replies sat in acpmux while the pane showed
  /// none); reconnect. Else back off. Stops idle, hidden, offline, opening, or after `quietChecks`.
  private quietCheck(): void {
    if (this.closed || !this.hasConnected || this.opening) return;
    if (this.socket?.readyState !== WebSocket.OPEN || this.endedSocket === this.socket) return;
    const sessionId = this.selectedSessionId;
    if (!sessionId || !pageShown() || !this.workingNow() || this.hostHidden) return;
    // The chat's attach is still out: it reads the chat itself.
    if (this.attachedGeneration !== this.selectionGeneration) return this.armQuietWatch();
    if (Date.now() - this.chatEventAt < quietDelay(this.quietChecks)) return this.armQuietWatch();
    this.quietChecks += 1;
    const socket = this.socket;
    this.checkStall(sessionId, "quiet", (missed) => {
      // Missed: `recoverStall` rewatches.
      if (missed || this.closed || this.socket !== socket) return;
      this.armQuietWatch();
    });
  }

  /// Syncs acpmux's view of the selected chat. Requests run on separate tasks, so each view waits
  /// for its attach and the prior view, keeping its snapshot: away-then-back stays unread.
  private syncView(): void {
    const generation = this.selectionGeneration;
    const visible = pageShown();
    const attending = readerHere();
    const selected = this.selectedSessionId;
    // Mark a daemon `quietHidden` hole synchronously when going hidden, so a turn boundary arriving
    // before `_acpmux/view` settles never looks contiguous in `wholeSeq` / `currentTail`.
    if (!visible && selected && this.attachedGeneration === generation)
      this.quietHiddenHole ??= { sessionId: selected, generation, afterSeq: this.lastSeq };
    const onScreen = this.onScreen;
    const seenSeq = onScreen && onScreen.sessionId === this.selectedSessionId ? onScreen.seq : undefined;
    const line = this.since;
    const cutoverSeq = visible && attending && line?.sessionId === this.selectedSessionId ? line?.seq : undefined;
    // What the person had read when this view was asked, before a frozen page's missed rows land.
    const readTo = selected ? this.readThrough(selected) : undefined;
    this.viewSync = this.viewSync.then(async () => {
      await this.attaching;
      const sessionId = this.selectedSessionId;
      if (
        generation !== this.selectionGeneration ||
        !sessionId ||
        this.closed ||
        this.shownToAcpmux?.sessionId !== sessionId
      )
        return;
      if (
        this.shownToAcpmux.visible === visible &&
        this.shownToAcpmux.attending === attending &&
        this.shownToAcpmux.cutoverSeq === cutoverSeq
      ) {
        if (visible && this.quietHiddenHole?.sessionId === sessionId && this.quietHiddenHole.generation === generation)
          this.quietHiddenHole = undefined;
        return;
      }
      // Whether the page stayed shown since the last view it told acpmux: a return to it is in place.
      const stayed = this.shownToAcpmux.visible;
      await this.typed("_acpmux/view", {
        sessionId,
        visible,
        attending,
        ...(cutoverSeq === undefined ? {} : { cutoverSeq }),
        ...(attending ? {} : seenSeq === undefined ? {} : { seenSeq }),
      }).then(
        (done) => {
          if (generation === this.selectionGeneration && this.selectedSessionId === sessionId) {
            this.shownToAcpmux = { sessionId, visible, attending, cutoverSeq };
            if (visible && attending) {
              // A chat picked while hidden has no cursor until its attach: read it now, from the attach.
              const read = readTo ?? this.readThrough(sessionId);
              // The person read further on another client (their phone): this page's line, drawn from
              // its own cursor, went over replies they had read there (review of cmux#75845).
              const through = done?.readThrough;
              const to = typeof through === "number" && (typeof read !== "number" || through > read) ? through : read;
              if (to !== read && typeof to === "number" && to > (this.readThrough(sessionId) ?? -1)) {
                this.cursor = { sessionId, seq: to };
                // A pane that stayed on screen keeps its view (`attentionChanged`), as `takeReturn` does.
                if (pageShown()) this.markSeen(sessionId, stayed);
              }
              this.takeReturn(sessionId, done?.lastReturn, stayed, to);
            }
            // `_acpmux/lagged {reason: "hidden"}` is queued before this reply (server/view.rs), so
            // any missed events are already tracked by `gapReads` / `lagRead`.
            if (visible) {
              if (this.quietHiddenHole?.sessionId === sessionId && this.quietHiddenHole.generation === generation)
                this.quietHiddenHole = undefined;
            } else {
              this.quietHiddenHole ??= { sessionId, generation, afterSeq: this.lastSeq };
            }
          }
        },
        () => undefined,
      );
    });
  }

  /// acpmux's answer to the person's return (`_acpmux/view` `lastReturn`, hub/seen.rs): turns ended after
  /// `since` while they were away. The page places the line from its own rows when it shows (`markSeen`),
  /// but a page Chromium froze while hidden has not read those turns yet at that moment, found nothing
  /// after its cursor, and then marked them seen as they arrived: no line. acpmux's count is the one the
  /// daemon kept while the page could not run, so a return the page drew no line for takes it. acpmux
  /// keeps a return while anyone attends the chat: one from before what the page read (`readTo`) is old,
  /// and a chat never read (no cursor) draws no line, as in `markSeen`.
  private takeReturn(
    sessionId: string,
    back: LastReturn | null | undefined,
    stayed: boolean,
    readTo: number | null | undefined,
  ): void {
    if (!back || back.turns <= 0 || this.since?.sessionId === sessionId || !pageShown()) return;
    if (typeof readTo !== "number" || back.since < readTo) return;
    const { since: seq, turns } = back;
    this.since = { sessionId, seq, turns, ...(stayed ? { inPlace: true as const } : { lands: true as const }) };
    this.placeSince();
    this.syncView();
  }

  /// Records rows truly on screen, after layout changes (not per scroll); gated on page and attention.
  markSeenRows(sessionId: string, rows: readonly { id: string; seq?: number }[]): void {
    let seq = -1;
    for (const row of rows) {
      const through = Math.max(typeof row.seq === "number" ? row.seq : -1, this.rows.seqOf(row.id) ?? -1);
      if (through > seq) seq = through;
    }
    if (seq >= 0) this.markSeenThrough(sessionId, seq);
  }

  markSeenThrough(sessionId: string, seq: number): void {
    if (!Number.isFinite(seq) || seq < 0) return;
    const kept = this.onScreen;
    if (kept?.sessionId !== sessionId || kept.seq < seq) this.onScreen = { sessionId, seq };
    if (!pageShown() || !readerHere()) return;
    const cursor = this.cursor;
    if (cursor?.sessionId === sessionId && cursor.seq !== null && cursor.seq >= seq) return;
    const previous = this.sentSeen;
    if (previous?.sessionId === sessionId && previous.seq >= seq) return;
    this.sentSeen = { sessionId, seq };
    const generation = this.selectionGeneration;
    this.viewSync = this.viewSync.then(async () => {
      await this.attaching;
      if (
        generation !== this.selectionGeneration ||
        this.closed ||
        !pageShown() ||
        !readerHere() ||
        this.selectedSessionId !== sessionId
      ) {
        if (this.sentSeen?.sessionId === sessionId && this.sentSeen.seq === seq) this.sentSeen = undefined;
        return;
      }
      await this.typed("_acpmux/seen", { sessionId, seq }).then(
        (done) => {
          const through = typeof done?.readThrough === "number" ? done.readThrough : seq;
          const now = this.cursor;
          if (this.selectedSessionId !== sessionId) return;
          if (now?.sessionId !== sessionId || now.seq === null || now.seq < through)
            this.cursor = { sessionId, seq: through };
        },
        () => {
          if (this.sentSeen?.sessionId === sessionId && this.sentSeen.seq === seq) this.sentSeen = undefined;
        },
      );
    });
  }

  /// Return, view unmoved: on-screen rows are seen; no layout callback ran.
  private seenOnReturn(sessionId: string): void {
    const kept = this.onScreen;
    if (kept?.sessionId === sessionId) this.markSeenThrough(sessionId, kept.seq);
  }

  /// Persisted cursor from attach; none = never focused, so no first-open marker.
  private takeCursor(sessionId: string, result: { readThrough?: unknown } | undefined): void {
    const through = result?.readThrough;
    if (typeof through !== "number" && through !== null) return;
    const now = this.cursor;
    if (now?.sessionId === sessionId && typeof now.seq === "number" && (through === null || now.seq > through)) return;
    this.cursor = { sessionId, seq: through };
    if (this.selectedSessionId === sessionId && pageShown()) this.markSeen(sessionId);
  }

  /// Cutover = persisted cursor + rows after it. No cursor: never focused, no line.
  /// The seq the person read the chat through: acpmux's cursor, or past it what the page sent as seen.
  private readThrough(sessionId: string): number | null | undefined {
    const kept = this.cursor?.sessionId === sessionId ? this.cursor.seq : undefined;
    const sent = this.sentSeen?.sessionId === sessionId ? this.sentSeen.seq : undefined;
    return typeof kept === "number" && sent !== undefined ? Math.max(kept, sent) : kept;
  }

  private markSeen(sessionId: string, inPlace = false): void {
    const cursor = this.readThrough(sessionId);
    const previousCutover = this.since?.sessionId === sessionId ? this.since.seq : undefined;
    const turns = typeof cursor === "number" ? this.rows.turnsAfter(cursor) : 0;
    if (typeof cursor === "number" && turns > 0) {
      const drawn = this.since;
      // Reshown: open at the line (`lands`, App.tsx; #51709); `inPlace` keeps the view.
      if (!(drawn?.sessionId === sessionId && drawn.seq === cursor && drawn.turns === turns))
        this.since = {
          sessionId,
          seq: cursor,
          turns,
          ...(inPlace ? { inPlace: true as const } : { lands: true as const }),
        };
    } else if (this.since?.sessionId !== sessionId || typeof cursor === "number" || cursor === null) {
      this.since = undefined;
    }
    this.placeSince();
    // Publish line before readThrough advances.
    if (this.since?.seq !== previousCutover) this.syncView();
    this.sessions = this.sessions.map((session) =>
      session.sessionId === sessionId && (session.unread === true || session.unreadTurns)
        ? { ...session, unread: false, unreadTurns: 0 }
        : session,
    );
    this.seenOnReturn(sessionId);
  }

  /// "New since you looked" (`markSeen`) after `since.seq`; reset re-places it.
  /// `lands`: set by a return; the view opens there (App.tsx).
  private since?: Omit<AcpmuxSince, "key"> & { sessionId: string; lands?: true };
  /// Only the last recap kept, dismissal too.
  private latestRecap?: { sessionId: string; seq: number; since?: number; recap?: AcpmuxRecap };
  /// `foldOlder`: an older reply may span `since.seq`; re-place the divider.
  private sinceStale = false;
  private placeSince(): void {
    const since = this.since;
    if (!since || since.sessionId !== this.selectedSessionId) {
      if (this.rows.has(SINCE_DIVIDER)) this.rows.delete(SINCE_DIVIDER);
      return;
    }
    // Move this return's early recap onto it.
    const latest = this.latestRecap;
    const recap =
      !since.recap && latest?.sessionId === since.sessionId && latest.since === since.seq ? latest.recap : undefined;
    if (latest && recap) {
      this.rows.delete(`recap-${latest.seq}`);
      this.since = { ...since, recap };
      return this.placeSince();
    }
    const drawn = this.rows.get(SINCE_DIVIDER);
    if (
      !this.sinceStale &&
      drawn?.since?.seq === since.seq &&
      drawn.since.turns === since.turns &&
      drawn.since.recap === since.recap &&
      drawn.since.inPlace === since.inPlace
    )
      return;
    this.sinceStale = false;
    this.rows.setAt(this.rows.placeAfter(since.seq), {
      id: SINCE_DIVIDER,
      version: (drawn?.version ?? 0) + 1,
      at: drawn?.at ?? Date.now(),
      kind: SINCE_DIVIDER,
      since: {
        key: `${since.sessionId}:${since.seq}`,
        seq: since.seq,
        turns: since.turns,
        ...(since.recap && { recap: since.recap }),
        ...(since.inPlace && { inPlace: true as const }),
      },
    });
  }

  private recordRecap(event: EventRecord, msg: { text?: unknown; awayMs?: unknown; since?: unknown }): void {
    if (typeof msg.text !== "string" || !msg.text.trim()) return;
    const sessionId = this.selectedSessionId ?? "";
    const previous = this.latestRecap;
    if (previous?.sessionId === sessionId && event.seq <= previous.seq) return;
    if (previous?.sessionId === sessionId) this.rows.delete(`recap-${previous.seq}`);
    if (this.since?.sessionId === sessionId && this.since.recap) {
      this.since = { ...this.since, recap: undefined };
    }
    const key = `${sessionId}:${event.seq}`;
    const recap = recapDismissed(key)
      ? undefined
      : {
          key,
          text: msg.text.trim(),
          awayMs: typeof msg.awayMs === "number" ? msg.awayMs : undefined,
        };
    this.latestRecap = {
      sessionId,
      seq: event.seq,
      since: typeof msg.since === "number" ? msg.since : undefined,
      recap,
    };
    if (recap) {
      const since = this.since;
      if (since?.sessionId === sessionId && msg.since === since.seq) this.since = { ...since, recap };
      else {
        const id = `recap-${event.seq}`;
        this.rows.set(id, { id, version: 1, at: event.at, kind: "recap", recap });
      }
    }
    this.placeSince();
  }

  /// Refused peer start's target until select or new start; host-scoped, not path.
  private pendingPeerTrust?: { peer?: string; generation: number };
  /// Failed sessionless trust ask; never a shown chat's; ends on select/leave/start.
  private refusedPeerTrust?: { peer?: string; generation: number };
  private get newChatTrustRoute(): { peer?: string; generation: number } | undefined {
    const route = this.pendingPeerTrust ?? this.refusedPeerTrust;
    return route?.generation === this.selectionGeneration ? route : undefined;
  }
  get trustPeer(): string | undefined {
    if (this.selectedSessionId) return this.summary?.peer;
    const route = this.newChatTrustRoute;
    return route ? route.peer : this.host.peer;
  }
  private trustTarget(write = false): { peer?: string; sessionId?: string } {
    const peer = this.trustPeer;
    if (this.selectedSessionId) {
      if (write && peer) {
        const id = this.summary?.sessionId;
        return { sessionId: typeof id === "string" && id ? id : this.selectedSessionId, peer };
      }
      return { sessionId: this.selectedSessionId };
    }
    return peer ? { peer } : {};
  }

  /// Whether the user trusts `cwd` (folderTrust.ts).
  trustGet(cwd: string): Promise<unknown> {
    return this.request("acp.trust.get", {
      cwd,
      ...this.trustTarget(),
    });
  }

  /// acpmux record, not agent configs (folderTrust.ts).
  trustSet(cwd: string, level: string): Promise<unknown> {
    return this.request("acp.trust.set", {
      cwd,
      level,
      ...this.trustTarget(true),
    });
  }

  startRace(request: RaceStart): Promise<RaceRecord> {
    return this.request("_acpmux/race/start", request);
  }

  getRace(parent: string, raceId: string): Promise<RaceRecord> {
    return this.request("_acpmux/race/get", { parent, raceId });
  }

  getRaceStats(parent: string): Promise<unknown> {
    return this.request("_acpmux/race/stats", { parent });
  }

  async listRaces(parent: string): Promise<RaceRecord[]> {
    const result = await this.request("_acpmux/race/list", { parent });
    return result.races;
  }

  cancelRace(parent: string, raceId: string): Promise<RaceRecord> {
    return this.request("_acpmux/race/cancel", { parent, raceId });
  }

  watchRaces(listener: (race: RaceRecord) => void): () => void {
    this.raceListeners.add(listener);
    return () => void this.raceListeners.delete(listener);
  }

  /// Chat `sessionId`'s background processes (docs/background-processes.md), all: paged by
  /// `limit`/`nextCursor` like `acpmux process list` (cli/process.rs), as one unpaged reply holds
  /// only the newest (`omitted` counts the rest). No cursor: one read. No `processes`: no list, so
  /// Session Info shows the transcript's (processes.ts `backgroundCommands`, `listed`). A process on
  /// two pages keeps its first place, newer row. `omitted` is passed on. A failed page fails the read.
  ///
  /// `recent`: running ones, the `recent` last ended (`PROCESS_LIST_RECENT`) and those ended
  /// within `endedWithin` ms; `omitted`, `endedBefore` split (hub/processes.rs
  /// `list_recent_processes`). 56,000 shells were 66 MB of JSON. Not echoed: read whole.
  async listProcesses(
    sessionId: string,
    recent?: number,
    endedWithin?: number,
  ): Promise<{ processes?: unknown[]; omitted?: number; endedBefore?: number; recent?: number }> {
    if (recent !== undefined) {
      const reply = await this.request("_acpmux/process/list", {
        sessionId,
        recent,
        ...(endedWithin === undefined ? {} : { endedWithin }),
      }).then(
        (page) =>
          page as { processes?: unknown; recent?: unknown; omitted?: unknown; endedBefore?: unknown } | undefined,
        () => undefined,
      );
      // Echoed only if read; an older acpmux's unpaged list can miss an old running one.
      if (Array.isArray(reply?.processes) && reply.recent === recent) {
        const { omitted, endedBefore } = reply;
        return {
          processes: reply.processes,
          recent,
          ...(typeof omitted === "number" && omitted > 0 ? { omitted } : {}),
          ...(typeof endedBefore === "number" ? { endedBefore } : {}),
        };
      }
    }
    const processes: unknown[] = [];
    const at = new Map<string, number>();
    let listed = false;
    const read = new Set<string>();
    let cursor: string | undefined;
    // ends: no next cursor, or throws at PROCESS_LIST_MAX_PAGES
    for (let pages = 1; ; pages += 1) {
      const page = (await this.request("_acpmux/process/list", {
        sessionId,
        limit: PROCESS_LIST_PAGE,
        ...(cursor === undefined ? {} : { cursor }),
      })) as { processes?: unknown; nextCursor?: unknown; omitted?: unknown } | undefined;
      if (Array.isArray(page?.processes)) {
        listed = true;
        for (const row of page.processes) {
          const id = (row as { id?: unknown } | null)?.id;
          const seen = typeof id === "string" ? at.get(id) : undefined;
          if (seen !== undefined) processes[seen] = row;
          else {
            if (typeof id === "string") at.set(id, processes.length);
            processes.push(row);
          }
        }
      }
      const next = page?.nextCursor;
      if (typeof next !== "string" || next === "") {
        if (!listed) return {};
        const omitted = page?.omitted;
        return typeof omitted === "number" && omitted > 0 ? { processes, omitted } : { processes };
      }
      // A repeated cursor loops forever.
      // l10n-allow: daemon bug, never shown.
      if (read.has(next)) throw new Error(`process list: the daemon gave cursor ${next} twice`);
      // So would endless new cursors.
      // l10n-allow: daemon bug, never shown.
      if (pages >= PROCESS_LIST_MAX_PAGES) throw new Error(`process list: more than ${pages} pages`);
      read.add(next);
      cursor = next;
    }
  }

  /// Lightweight newest-first page of finished processes for `sessionId` (`_acpmux/process/list`
  /// with `order: "newest"`, `state: "finished"`, `summary: true`). Full output is fetched lazily
  /// via `tailProcess` only when a task is opened.
  async listFinishedProcessesPage(
    sessionId: string,
    limit: number,
    cursor?: string,
  ): Promise<{
    processes?: unknown[];
    nextCursor?: string | null;
    hasMore?: boolean;
    totalFinished?: number;
  }> {
    const reply = (await this.request("_acpmux/process/list", {
      sessionId,
      limit,
      ...(cursor ? { cursor } : {}),
      order: "newest",
      state: "finished",
      summary: true,
    })) as
      | {
          processes?: unknown;
          nextCursor?: unknown;
          hasMore?: unknown;
          totalFinished?: unknown;
        }
      | undefined;
    return {
      processes: Array.isArray(reply?.processes) ? reply.processes : [],
      nextCursor: typeof reply?.nextCursor === "string" ? reply.nextCursor : null,
      hasMore: reply?.hasMore === true || (typeof reply?.nextCursor === "string" && reply.nextCursor.length > 0),
      ...(typeof reply?.totalFinished === "number" ? { totalFinished: reply.totalFinished } : {}),
    };
  }

  /// Processes of `sessionId` started by `calls`, however old (hub/processes.rs
  /// `list_call_processes`); the page holds only `recent`. 1,000 calls per ask, resuming where a
  /// full reply stopped. No `answered`: fails; `useProcessRegistry` (processes.ts) reads all.
  async listProcessCalls(sessionId: string, calls: readonly string[]): Promise<unknown[]> {
    const processes: unknown[] = [];
    let from = 0;
    // ends: `from` rises each pass or throws
    while (from < calls.length) {
      const asked = calls.slice(from, from + PROCESS_LIST_PAGE);
      const reply = (await this.request("_acpmux/process/list", { sessionId, calls: asked })) as
        | { processes?: unknown; answered?: unknown }
        | undefined;
      const answered = reply?.answered;
      if (!Array.isArray(reply?.processes) || typeof answered !== "number" || answered < 1)
        // l10n-allow: registry falls back; never shown.
        throw new Error("process list: calls not read");
      processes.push(...reply.processes);
      from += Math.min(answered, asked.length);
    }
    return processes;
  }

  /// Run-elsewhere plan (runElsewhereModel.ts RunPlan); acpmux refuses agents.
  planRunElsewhere(sessionId: string, command: string): Promise<unknown> {
    return this.request("_acpmux/run_elsewhere/plan", { sessionId, command }, 45_000);
  }

  /// `{offerNow}` as a command starts: `offerOnly`, which reads no tree.
  peekRunElsewhere(sessionId: string, command: string): Promise<unknown> {
    return this.request("_acpmux/run_elsewhere/plan", { sessionId, command, offerOnly: true }, 10_000);
  }

  /// On `peer` as a bg task if `digest` still holds: `{task: {id, ...}}`.
  startRunElsewhere(
    sessionId: string,
    command: string,
    peer: string,
    digest: string,
    sendSecrets: string[],
  ): Promise<unknown> {
    return this.request("_acpmux/run_elsewhere/start", { sessionId, command, peer, digest, sendSecrets }, 60_000);
  }

  /// `{data (base64), nextByte, state, exitCode}`.
  bgOutput(sessionId: string, id: string, fromByte: number): Promise<unknown> {
    return this.request("_acpmux/bg/output", { sessionId, id, fromByte });
  }

  /// Tail plus record (hub/bg_tasks.rs `bg_output`), opened by "Background task finished: bg-…"
  /// (BackgroundTurnLine.tsx).
  bgTail(sessionId: string, id: string, maxBytes: number): Promise<unknown> {
    return this.request("_acpmux/bg/output", { sessionId, id, maxBytes });
  }

  /// Stops chat `sessionId`'s background task `id`.
  bgStop(sessionId: string, id: string): Promise<unknown> {
    return this.request("_acpmux/bg/stop", { sessionId, id }, 15_000);
  }

  /// `_acpmux/process_update`; returns remover.
  watchProcesses(listener: (process: unknown) => void): () => void {
    this.processListeners.add(listener);
    return () => void this.processListeners.delete(listener);
  }

  /// ≤ `maxBytes` (1 MiB cap): `{data (base64), fromByte, nextByte, eof}`; Claude Code only.
  tailProcess(processId: string, maxBytes: number): Promise<unknown> {
    return this.request("_acpmux/process/tail", { processId, maxBytes });
  }

  /// Claude's stop_task, Codex's terminate; 10 s timeout. The id (`<sessionId>/<taskId>`) scopes it:
  /// pane's chats only.
  killProcess(processId: string): Promise<unknown> {
    const sessionId = processId.split("/")[0] ?? "";
    return this.request("_acpmux/process/kill", { sessionId, processId }, 10_000);
  }

  /// Chat's sub-session concurrency: `maxRunning` (1–1000), or `null` to inherit (ancestor,
  /// workspace, settings, acpmux default). acpmux answers `{sessionId, subsessionLimits}`, logs
  /// `limits`; the summary takes it at once.
  ///
  /// A step names its `from`. Inherited limits move unrecorded: unless the own limit is known,
  /// acpmux is read first, stale `from` replaced: + on 16 when acpmux holds 20 sets 21, not 17.
  /// Changes chain, so quick clicks never reuse a number.
  setRunningLimit(sessionId: string, maxRunning: number | null, from?: number): Promise<void> {
    const run = this.limitsChain.then(() => this.applyRunningLimit(sessionId, maxRunning, from));
    this.limitsChain = run.catch(() => undefined);
    return run;
  }

  private async applyRunningLimit(sessionId: string, maxRunning: number | null, from?: number): Promise<void> {
    let value = maxRunning;
    if (value !== null && from !== undefined) {
      // Own limit is current only after this selection's attach; a kept tail may be stale.
      const attached = sessionId === this.selectedSessionId && this.attachedSession() === sessionId;
      const known = attached ? subsessionLimits(this.summary?.subsessionLimits) : undefined;
      const current = known?.maxRunningSource === "session" ? known : await this.readRunningLimit(sessionId);
      if (current && current.maxRunning !== from) value = clampRunning(current.maxRunning + (value - from));
    }
    const seen = this.limitsVersion;
    const result = await this.request("_acpmux/subsession/limits", { sessionId, maxRunning: value }, 10_000);
    this.takeRunningLimit(sessionId, result?.subsessionLimits, seen);
  }

  /// Reads acpmux's limits now (`_acpmux/subsession/limits`, no field). A read overtaken in flight
  /// (`limitsVersion` moved) may be stale, so it is retried up to `LIMIT_READS` times; if all were,
  /// the step is refused (the stepper shows acpmux's limit), never written from a stale number.
  private async readRunningLimit(sessionId: string) {
    for (let read = 0; read < LIMIT_READS; read++) {
      const seen = this.limitsVersion;
      const result = await this.request("_acpmux/subsession/limits", { sessionId }, 10_000);
      this.takeRunningLimit(sessionId, result?.subsessionLimits, seen);
      if (this.limitsVersion === seen) return subsessionLimits(result?.subsessionLimits);
    }
    // l10n-allow: dev error, unshown.
    throw new Error("the running limit kept changing while it was read");
  }

  /// A reply is current as of its request; it never undoes a newer `limitsVersion`
  /// (a streamed 20, then a late 9, would make + send 10).
  private takeRunningLimit(sessionId: string, limits: unknown, seen: number) {
    if (sessionId !== this.selectedSessionId || !limits || typeof limits !== "object") return;
    if (this.limitsVersion !== seen) return;
    this.summary = { ...this.summary, subsessionLimits: limits };
    this.emit("subsession limits");
  }

  /// Ctrl-B: backgrounds Claude Code work, `toolCallId`'s or all (`background_tasks`);
  /// `{backgrounded}`; other harnesses refused. Own 10 s timeout (request's only marks waiting,
  /// #35206); a late answer settles the request.
  backgroundWork(toolCallId?: string): Promise<unknown> {
    if (!this.selectedSessionId) return Promise.reject(new Error());
    const params = { sessionId: this.selectedSessionId, ...(toolCallId ? { toolCallId } : {}) };
    const request = this.request("_acpmux/process/background", params, 10_000);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(
        () =>
          reject(Object.assign(new Error(translate("error.timedOut")), { code: "native.timed_out", origin: "native" })),
        10_000,
      );
      request.then(
        (answer) => {
          clearTimeout(timer);
          resolve(answer);
        },
        (error: unknown) => {
          clearTimeout(timer);
          reject(error);
        },
      );
    });
  }

  /// Reads every chat's usage (Usage, sessions by usage) each time Session Info shows: list
  /// reads carry stale or none; turn ends bring it (`_acpmux/session_changed`).
  /// One read at a time, extras dropped (acpmux ≤ every 5 s); failure keeps numbers.
  refreshUsage(): void {
    if (this.closed || this.replayMode || this.usageRead) return;
    // Rank all chats, not page 1.
    wantAllSessions();
    this.usageRead = this.sessionPages
      .usage()
      .then((usage) => {
        if (this.closed) return;
        const sessions = withUsage(this.sessions, usage);
        const summary =
          typeof this.summary?.sessionId === "string" ? withUsage([this.summary as Session], usage)[0] : this.summary;
        if (sessions === this.sessions && summary === this.summary) return;
        this.sessions = sessions;
        this.summary = summary;
        this.emit("session changed");
      })
      .catch(() => undefined)
      .finally(() => {
        this.usageRead = undefined;
      });
  }

  /// Reconnects Claude Code MCP `server` via mcp_reconnect (`{}` or its error; others refused).
  /// In a switch's hold: the drawn chat (`actingSessionId`).
  /// Needs `_acpmux/mcp/reconnect` in the pane relay (cmux-agent-pane-policy).
  reconnectMcp(server: string): Promise<unknown> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return Promise.reject(new Error());
    return this.request(MCP_RECONNECT_METHOD, { sessionId, server }, 35_000);
  }

  /// Subagent `subagent`'s records, oldest first (`_acpmux/events {subagent}`), when the page
  /// lacks it (subagents/subagentOwnLog.ts). Newest page first, to `onNewest`, then ≤
  /// `SUBAGENT_LOG_PAGES` from the start: end, last reply at once; finished never reads running.
  /// Leo, 2026-11-27: "these take way too long to load i feel like.. regardless these needs to be faster"
  async readSubagentLog(subagent: string, onNewest?: (records: EventRecord[]) => void): Promise<EventRecord[]> {
    const sessionId = this.selectedSessionId;
    // l10n-allow: selection race; never shown.
    if (!sessionId) throw new Error("No chat");
    const page = (from: { afterSeq: number } | { beforeSeq: number }) =>
      this.typed("_acpmux/events", {
        sessionId,
        subagent,
        ...from,
        limit: KEPT_EVENTS,
        maxBytes: OLDER_PAGE_BYTES,
        kinds: ["transcript"],
      });
    const newestResult = await page({ beforeSeq: Number.MAX_SAFE_INTEGER });
    // l10n-allow: selection race; never shown.
    if (sessionId !== this.selectedSessionId) throw new Error("Session changed");
    const newest = records(newestResult?.events);
    if (newestResult?.hasMore !== true || newest.length === 0) return newest;
    onNewest?.(newest);
    const newestStart = Math.min(...newest.map((event) => event.seq));
    const found: EventRecord[] = [];
    let after = 0;
    for (let n = 0; n < SUBAGENT_LOG_PAGES; n += 1) {
      const result = await page({ afterSeq: after });
      // l10n-allow: selection race; never shown.
      if (sessionId !== this.selectedSessionId) throw new Error("Session changed");
      const events = records(result?.events).filter((event) => event.seq < newestStart);
      found.push(...events);
      if (result?.hasMore !== true || events.length === 0) break;
      after = Math.max(...events.map((event) => event.seq));
      if (after >= newestStart - 1) break;
    }
    return [...found, ...newest];
  }

  /// Running + latest ended subagents (hub/subagent_list.rs): Background tasks panel; undefined
  /// if unserved.
  async listSubagents(): Promise<SubagentListing | undefined> {
    const sessionId = this.selectedSessionId;
    if (!sessionId || this.capabilities?.has(SUBAGENT_LIST_CAPABILITY) !== true) return undefined;
    const result = await this.request("_acpmux/subagents", { sessionId }, 10_000);
    // l10n-allow: race; list kept.
    if (sessionId !== this.selectedSessionId) throw new Error("Session changed");
    return subagentListing(result);
  }

  /// Selected chat only (relay enforces).
  readWorkflowAgent(params: {
    sessionId: string;
    runId?: string;
    agentId: string;
    before?: number;
    after?: number;
  }): Promise<unknown> {
    // l10n-allow: selection race; never shown.
    if (params.sessionId !== this.selectedSessionId) return Promise.reject(new Error("Session changed"));
    return this.request("_acpmux/subagent_transcript", params, 15_000);
  }

  /// Retries `peer`, awaits doctor; returns peers. Settled non-`connected` is a refusal the
  /// offline banner shows.
  async reconnectPeer(peer: string): Promise<unknown> {
    const result = await this.request("_acpmux/peer_reconnect", { name: peer, wait: true }, 35_000);
    this.readPeers(result);
    const row = Array.isArray(result?.peers)
      ? result.peers.find((candidate: any) => candidate?.name === peer)
      : undefined;
    if (row?.state !== "connected") {
      const detail =
        typeof row?.error === "string"
          ? row.error
          : typeof row?.error?.message === "string"
            ? row.error.message
            : `peer ${peer} is ${typeof row?.state === "string" ? row.state : "unreachable"}`;
      throw new Error(detail);
    }
    // No `session_changed` is guaranteed; take the held copy once doctor says connected.
    const copy = this.peerCopy;
    if (copy?.offline && copy.peer === peer) await this.reattachPeerCopy(copy.sessionId);
    return result;
  }

  /// Stops a running subagent (Claude agent or workflow) via stop_task; it ends cancelled.
  /// Fails after 10 s unanswered.
  stopSubagent(subagentSessionId: string): Promise<unknown> {
    if (!this.selectedSessionId) return Promise.reject(new Error());
    // Ends "stopped by you" (`stopReasonOf`).
    const requested = this.subagentStops.requested;
    requested.add(subagentSessionId);
    return this.request(
      "_acpmux/subagent_stop",
      { sessionId: this.selectedSessionId, subagentSessionId },
      10_000,
    ).catch((error: unknown) => {
      requested.delete(subagentSessionId);
      throw error;
    });
  }

  /// Retry now (retryState.ts `runRetry`); refusals name codes (`retry.busy`).
  retry(method: string, params: Record<string, unknown>): Promise<unknown> {
    return this.request(method, params, 15_000);
  }

  /// `_meta.acpmux.capabilities`, or undefined if none.
  capabilities: ReadonlySet<string> | undefined;
  /// Row store or v1 (rows/chatSource.ts); a failure reopens as v1.
  private readonly chatRows = new ChatSource(postNative, {
    // Read per row: a fast pick has no row yet.
    context: (chat) => {
      const sessions = () => this.sessions;
      return {
        sessionId: chat,
        get harness() {
          return sessions().find((row) => row.sessionId === chat)?.harness;
        },
      };
    },
    rows: (sessionId) => {
      if (sessionId !== this.selectedSessionId) return;
      // First window ends the hold in one step.
      if (this.snapshotHold?.key === this.storeHold) this.releaseSnapshotsOnEmit(this.storeHold);
      this.emit();
    },
    fell: (sessionId) => {
      if (sessionId === this.selectedSessionId) this.select(sessionId).catch(ignore);
    },
  });
  /// Hold until store's first window.
  private storeHold = 0;

  /// Durable draft; the open's first read uses `earlyDraft` once, on this connection.
  readDraft(sessionId: string): Promise<unknown> {
    const early = this.earlyDraft;
    this.earlyDraft = undefined;
    // Fresh only: other hosts share drafts.
    if (
      early &&
      early.sessionId === sessionId &&
      early.socket === this.socket &&
      Date.now() - early.at <= EARLY_DRAFT_FRESH_MS
    )
      return early.read;
    return this.afterAdoptStart(sessionId, () => this.request("_acpmux/draft_get", { sessionId }));
  }

  /// Saves or clears the draft.
  writeDraft(sessionId: string, text: string): Promise<unknown> {
    // A draft read before this write is older than it.
    if (this.earlyDraft?.sessionId === sessionId) this.earlyDraft = undefined;
    return this.afterAdoptStart(sessionId, () => this.request("_acpmux/draft_set", { sessionId, text }));
  }

  /// Unsent chips in order with contents; older daemons omit `attachments`.
  readDraftAttachments(sessionId: string): Promise<unknown> {
    return this.afterAdoptStart(sessionId, () => this.request("_acpmux/draft_get", { sessionId, attachments: true }));
  }

  /// Saves chips (`[]` clears); contentless chips keep acpmux's; `{held}`; older refuse.
  writeDraftAttachments(sessionId: string, attachments: unknown[]): Promise<unknown> {
    return this.afterAdoptStart(sessionId, () => this.request("_acpmux/draft_set", { sessionId, attachments }));
  }

  /// Runs a draft request of `sessionId` once its adopt is over, when that chat drew before its
  /// agent started (`adoptStarting`): until then the host does not count the chat as this pane's
  /// and refuses the request. A failed start lets it go too, and acpmux answers it. Any other
  /// chat's goes at once.
  private afterAdoptStart<T>(sessionId: string, go: () => Promise<T>): Promise<T> {
    const starting = this.adoptStarting(sessionId);
    return starting ? starting.then(go, go) : go();
  }

  /// `{bookmarks: [seq...]}` (bookmarks.ts).
  readBookmarks(sessionId: string): Promise<unknown> {
    return this.request("_acpmux/bookmark_get", { sessionId });
  }

  /// Toggles `seq`'s mark; answers all marks.
  setBookmark(sessionId: string, seq: number, bookmarked: boolean): Promise<unknown> {
    return this.request("_acpmux/bookmark_set", { sessionId, seq, bookmarked });
  }

  /// cmux-next.json's prompts (savedPrompts.ts).
  listPrompts(): Promise<unknown> {
    return this.request("_acpmux/prompts_list", {});
  }

  /// Upserts prompt `name`; returns its row.
  savePrompt(name: string, text: string): Promise<unknown> {
    return this.request("_acpmux/prompts_save", { name, text });
  }

  /// Deletes the saved prompt `name`.
  deletePrompt(name: string): Promise<unknown> {
    return this.request("_acpmux/prompts_delete", { name });
  }

  /// Newest first, chips without contents (`{drafts}`).
  listStash(chat: string): Promise<unknown> {
    return this.request("_acpmux/stash_list", { chat });
  }

  /// Push, replacing `replaces` if given; `{draft}`.
  pushStash(chat: string, text: string, attachments: readonly unknown[], replaces?: string): Promise<unknown> {
    return this.request("_acpmux/stash_push", { chat, text, attachments, ...(replaces ? { replaces } : {}) });
  }

  /// Stashed draft `id` of `chat`, whole (`{draft}`).
  getStash(chat: string, id: string): Promise<unknown> {
    return this.request("_acpmux/stash_get", { chat, id });
  }

  /// Drops stashed draft `id` of `chat`.
  dropStash(chat: string, id: string): Promise<unknown> {
    return this.request("_acpmux/stash_drop", { chat, id });
  }

  /// One write (a new chat's, once sessioned).
  moveStash(chat: string, to: string): Promise<unknown> {
    return this.request("_acpmux/stash_move", { chat, to });
  }

  /// Files matching `query`, best first (fileSearchModel.ts); native host runs
  /// `git.files.search`, mock mode's daemon answers.
  fileSearch(path: string | undefined, query: string, limit: number): Promise<unknown> {
    if (this.gitRoute === "daemon") return this.request("file.search", { ...(path ? { path } : {}), query, limit });
    const sessionId = this.selectedSessionId;
    const summary = this.summary?.sessionId === sessionId ? this.summary : undefined;
    const entry = this.sessions.find((session) => session.sessionId === sessionId);
    const cwd = path ?? text(summary?.cwd) ?? text(entry?.cwd);
    if (!cwd) return Promise.reject(new Error(translate("error.noFolderSearch")));
    return postNative("file.search", { cwd, query, limit });
  }

  /// Scope changes (changes/model.ts); `narrow`: files, context (wholeFile.ts).
  gitDiff(scope: string, narrow: { paths?: string[]; context_lines?: number } = {}): Promise<unknown> {
    return this.git("git.diff", { scope, include_patch: true, ...narrow });
  }

  /// Totals, no patch: Session Info's Changes (changeCounts.ts). Labs asks once; others skip IO.
  async liveTreeStatus(sessionId: string): Promise<unknown> {
    const reply = await this.request("_acpmux/info", { sessionId, waitLogs: false, includeLiveTree: true }, 5000);
    return (reply as { liveTree?: unknown } | null)?.liveTree;
  }

  gitDiffCounts(scope: string): Promise<unknown> {
    return this.git("git.diff", { scope, include_patch: false });
  }

  /// Branch, upstream, ahead/behind.
  gitStatus(): Promise<unknown> {
    return this.git("git.status", {});
  }

  /// `git.commit`; changes/gitWrite.ts builds params and key.
  gitCommit(params: Record<string, unknown>): Promise<unknown> {
    if (this.gitRoute === "daemon") return Promise.reject(new Error(translate("error.noFolderChanges")));
    return this.git("git.commit", params);
  }

  /// `git.push`; never forced.
  gitPush(params: Record<string, unknown>): Promise<unknown> {
    if (this.gitRoute === "daemon") return Promise.reject(new Error(translate("error.noFolderChanges")));
    return this.git("git.push", params);
  }

  /// Stage/unstage files named as `git.diff` does; native host on this Mac only.
  gitStage(paths: string[], unstage: boolean): Promise<unknown> {
    if (this.gitRoute === "daemon") return Promise.reject(new Error(translate("error.noFolderChanges")));
    return this.git(unstage ? "git.unstage" : "git.stage", { paths });
  }

  /// Stage/unstage the hunk matching `hunk` (lines as `git.diff` showed); renames add old path.
  gitStageHunk(paths: string[], hunk: string[], unstage: boolean): Promise<unknown> {
    if (this.gitRoute === "daemon") return Promise.reject(new Error(translate("error.noFolderChanges")));
    return this.git(unstage ? "git.unstageHunk" : "git.stageHunk", { paths, hunk });
  }

  /// Opens the branch's PR (`{url, number}`); `threads` reads review threads; `merge` (number,
  /// url) merges (cx-ncc.77.4). Native host only.
  gitPullRequest(params: { action?: "threads" | "merge"; number?: number; url?: string } = {}): Promise<unknown> {
    if (this.gitRoute === "daemon") return Promise.reject(new Error(translate("error.noFolderChanges")));
    return this.git("git.pullRequest", params);
  }

  /// Rust reads the chat's PR into bounded prompt context; never sends or merges.
  async pullRequestAction(params: { url: string; headSha?: string; action: string }): Promise<unknown> {
    const sessionId = this.selectedSessionId;
    if (!sessionId) return Promise.reject(new Error(translate("error.notOpen")));
    const generation = this.selectionGeneration;
    const result = await this.request(
      "_acpmux/pull_request_action",
      { sessionId, ...params },
      95_000,
      () => generation === this.selectionGeneration && sessionId === this.selectedSessionId,
    );
    if (this.closed || generation !== this.selectionGeneration || sessionId !== this.selectedSessionId)
      throw new Error(translate("error.notOpen"));
    return result;
  }

  /// Native host (or mock daemon) runs git, not acpmux. A turn's changes: `from` vs `to`.
  gitCheckpointDiff(from: string, to: string): Promise<unknown> {
    return this.git("git.checkpoint.diff", { from, to, include_patch: true });
  }

  private git(
    method:
      | "git.diff"
      | "git.status"
      | "git.checkpoint.diff"
      | "git.commit"
      | "git.push"
      | "git.stage"
      | "git.unstage"
      | "git.stageHunk"
      | "git.unstageHunk"
      | "git.pullRequest",
    params: Record<string, unknown>,
  ): Promise<unknown> {
    const sessionId = this.selectedSessionId;
    const summary = this.summary?.sessionId === sessionId ? this.summary : undefined;
    const entry = this.sessions.find((session) => session.sessionId === sessionId);
    const cwd = text(summary?.cwd) ?? text(entry?.cwd);
    if (!sessionId || !cwd) return Promise.reject(new Error(translate("error.noFolderChanges")));
    // Host reads on the session's machine (its daemon for Cloud/SSH); no page check.
    // Commit/push need a folder on this Mac.
    const asked =
      this.gitRoute === "daemon"
        ? this.request(method, { sessionId, cwd, ...params })
        : postNative(method, { cwd, ...params });
    // Status names its session; commit/push for another is refused.
    return method === "git.status"
      ? asked.then((value) =>
          value && typeof value === "object" ? { ...(value as object), session_id: sessionId } : value,
        )
      : asked;
  }

  /// Typed `request` (`protocol/generated`).
  private typed<M extends AcpmuxRequestName>(
    method: M,
    params: AcpmuxRequests[M]["params"],
    deadline?: number,
  ): Promise<AcpmuxRequests[M]["result"]> {
    return typedRequest((name, body, until) => this.request(name, body, until), method, params, deadline);
  }
  private browserMaySend(method?: string): boolean {
    return (
      !this.host.browserDevice ||
      !!(
        this.browserIdentity &&
        browserDeviceIsCurrent(this.browserIdentity) &&
        (this.browserDeviceReady ||
          method === "_acpmux/device_enroll" ||
          method === "_acpmux/device_challenge" ||
          method === "_acpmux/device_hello")
      )
    );
  }

  private request(
    method: string,
    params: Record<string, unknown>,
    deadline?: number,
    maySend?: () => boolean,
  ): Promise<any> {
    if (!this.browserMaySend(method)) return Promise.reject(browserDeviceError());
    if (this.socket?.readyState !== WebSocket.OPEN)
      return Promise.reject(
        Object.assign(new Error(translate("error.notOpen")), {
          code: "native.not_connected",
          origin: "native",
        }),
      );
    const socket = this.socket;
    const id = this.nextRequest++;
    const text = JSON.stringify({ jsonrpc: "2.0", id, method, params });
    // Waited requests use only their connection; a throwing send fails and frees its slot.
    const send = () => {
      if (this.socket !== socket || socket.readyState !== WebSocket.OPEN) return;
      try {
        if (!this.browserMaySend(method)) throw browserDeviceError();
        if (maySend && !maySend()) throw staleContinuation();
        this.wire.sent(text, method, id);
        socket.send(text);
        const entry = this.pending.get(id);
        if (entry) {
          entry.sentAt = Date.now();
          this.requestStrikes.delete(id);
          this.armRequestCheck();
        }
      } catch (error) {
        const request = this.pending.get(id);
        this.noteRequestSettled(id);
        this.pending.delete(id);
        if (request?.timer) clearTimeout(request.timer);
        this.budget.settled(id);
        request?.reject(error instanceof Error ? error : new Error(String(error)));
      }
    };
    const result = this.expectReply(
      id,
      method,
      deadline ?? (this.chatOpenMethod(method) ? CHAT_OPEN_PROGRESS_MS : undefined),
      waitsForSlot(method, params) ? send : undefined,
    );
    this.budget.admit(id, method, send, params);
    // Old relay refused an unknown key (relaySkew.ts, cmux#55066): drop one per try; ends.
    return result.catch((error: unknown) => {
      const key = unknownParamRefused(error, params);
      if (key === undefined) throw error;
      this.wire.lifecycle("relay refused an unknown param, sent again without it", { method, key });
      return this.request(method, withoutParam(params, key), deadline, maySend);
    });
  }

  /// Chat open waits on it (`CHAT_OPEN_METHODS`)? A following acpmux's watch never; an older
  /// one's paced list (`list.paced`) does.
  private chatOpenMethod(method: string): boolean {
    if (method === "_acpmux/watch" && this.sessionPages.follows) return false;
    return CHAT_OPEN_METHODS.has(method);
  }

  /// `send` resends after a busy refusal; without it (native or non-read), busy fails.
  private expectReply(id: number | string, method: string, deadline?: number, send?: () => void): Promise<any> {
    return new Promise((resolve, reject) => {
      // `deadline` is a progress mark, not a failure: a live daemon's late reply still wins.
      const timer = deadline
        ? setTimeout(() => {
            const request = this.pending.get(id);
            if (!request || request.waiting) return;
            this.markWaiting(request);
            // Waiting shows only after an unanswered probe (`probeDaemon`).
            if (this.daemonUnprobed()) this.daemonWaitingSince ??= Date.now();
            this.armDaemonLiveness();
            this.emit("waiting: daemon");
          }, deadline)
        : undefined;
      this.pending.set(id, {
        resolve,
        reject: (error: unknown) => {
          warnIfNotAllowlisted(method, error);
          reject(error);
        },
        timer,
        send: send ?? (() => {}),
        busy: send ? 0 : BUSY_TRIES,
        retryable: Boolean(send),
        since: Date.now(),
        method,
      });
    });
  }

  private markWaiting(request: { waiting?: boolean }): void {
    if (request.waiting) return;
    request.waiting = true;
    this.waitingRequests += 1;
  }

  private noteRequestSettled(id: number | string): void {
    const wasWaiting = this.daemonWaitingSince !== undefined;
    const request = this.pending.get(id);
    if (request?.waiting) {
      request.waiting = false;
      this.waitingRequests -= 1;
    }
    if (this.waitingRequests === 0) {
      this.daemonWaitingSince = undefined;
      this.daemonProbe = undefined;
      if (this.daemonLivenessTimer !== undefined) clearTimeout(this.daemonLivenessTimer);
      this.daemonLivenessTimer = undefined;
    }
    if (wasWaiting && this.daemonWaitingSince === undefined) this.emit("daemon resumed");
    // Re-timed from the requests left, so a page with none pending wakes for nothing.
    if (!this.requestCheck && this.requestCheckTimer !== undefined) {
      clearTimeout(this.requestCheckTimer);
      this.requestCheckTimer = undefined;
      this.armRequestCheck(id);
    }
  }

  /// Daemon checks while a request waits (`DAEMON_PROBE_AFTER_MS`/`_ANSWER_MS`, else
  /// `DAEMON_LIVENESS_GRACE_MS`); one timer.
  private armDaemonLiveness(): void {
    if (this.daemonLivenessTimer !== undefined || this.closed) return;
    const probe = this.daemonProbe;
    const due = this.daemonUnprobed()
      ? this.daemonLastFrameAt + AcpmuxDirectClient.DAEMON_LIVENESS_GRACE_MS
      : probe
        ? probe.at + AcpmuxDirectClient.DAEMON_PROBE_ANSWER_MS
        : this.daemonProbeFrom() + AcpmuxDirectClient.DAEMON_PROBE_AFTER_MS;
    this.daemonLivenessTimer = setTimeout(
      () => {
        this.daemonLivenessTimer = undefined;
        this.checkDaemonLiveness();
      },
      Math.max(0, due - Date.now()),
    );
  }

  /// Remote chat or probe refused: no probe.
  private daemonUnprobed(): boolean {
    return this.origin === "remote" || this.daemonProbeRefused;
  }

  /// Oldest waiting send or last proof, if later.
  private daemonProbeFrom(): number {
    let oldest = Date.now();
    for (const entry of this.pending.values()) if (entry.waiting && entry.since < oldest) oldest = entry.since;
    return Math.max(oldest, this.daemonProvedAt);
  }

  /// Daemon-made (`daemonFrameAt`).
  private fromDaemon(message: Reply | Notification): boolean {
    if (!("id" in message) || message.id === undefined || message.id === null) {
      return "method" in message && !hostNotification(message as Notification);
    }
    if (!("result" in message) || message.error) return false;
    const request = this.pending.get(message.id as number | string);
    return request !== undefined && request.method !== "_acpmux/status";
  }

  private checkDaemonLiveness(): void {
    const socket = this.socket;
    if (this.closed || this.waitingRequests === 0 || !socket || socket.readyState !== WebSocket.OPEN) {
      this.daemonProbe = undefined;
      return;
    }
    const now = Date.now();
    const probe = this.daemonProbe;
    if (this.daemonUnprobed()) {
      // Older bound: 2 min with no frame.
      if (now - this.daemonLastFrameAt >= AcpmuxDirectClient.DAEMON_LIVENESS_GRACE_MS) {
        return this.daemonGone(socket, now);
      }
    } else if (probe && this.daemonFrameAt > probe.at) {
      // Starved, not dead: daemon frames since the probe prove it alive; time the next probe from
      // them; the late answer is stale (ask-0e0d5a479b).
      this.daemonProvedAt = this.daemonFrameAt;
      this.daemonProbe = undefined;
      const wasWaiting = this.daemonWaitingSince !== undefined;
      this.daemonWaitingSince = undefined;
      if (wasWaiting) this.emit("daemon resumed");
    } else if (probe) {
      // Open, yet the probe went unanswered.
      if (now - probe.at >= AcpmuxDirectClient.DAEMON_PROBE_ANSWER_MS) return this.daemonGone(socket, now);
    } else if (now - this.daemonProbeFrom() >= AcpmuxDirectClient.DAEMON_PROBE_AFTER_MS) {
      this.probeDaemon(socket);
    }
    this.armDaemonLiveness();
  }

  /// Drops `socket` as if closed (requests fail, pane re-handshakes); a dead peer's
  /// `close()` may report late.
  private daemonGone(socket: WebSocket, now: number): void {
    this.daemonProbe = undefined;
    this.wire.lifecycle("liveness timeout", { quietForMs: now - this.daemonLastFrameAt });
    this.connectionEnded(socket, "liveness");
    try {
      socket.close();
    } catch {
      // Already closing: the pane has left it either way.
    }
  }

  /// Probe reply. An acpmux result or error (busy, unknown method): alive. Host refusal
  /// (`remote.unsupported`, relay): unprobeable, keep `DAEMON_LIVENESS_GRACE_MS`. Other host
  /// errors (`data.origin: "native"`): no proof; the deadline gives up.
  private probeAnswered(message: Reply): void {
    const data = message.error?.data as { code?: unknown; origin?: unknown } | undefined;
    const refused = probeRefusals.has(String(data?.code));
    if (message.error && !refused && data?.origin === "native") return;
    this.daemonProbe = undefined;
    const wasWaiting = this.daemonWaitingSince !== undefined;
    if (refused) {
      this.daemonProbeRefused = true;
      this.wire.lifecycle("liveness probe refused", { code: String(data?.code) });
      // No probe here: older bound.
      if (this.waitingRequests > 0) this.daemonWaitingSince ??= Date.now();
    } else {
      this.daemonProvedAt = Date.now();
      this.daemonWaitingSince = undefined;
    }
    if (this.daemonLivenessTimer !== undefined) clearTimeout(this.daemonLivenessTimer);
    this.daemonLivenessTimer = undefined;
    if (this.waitingRequests > 0) this.armDaemonLiveness();
    if (wasWaiting && this.daemonWaitingSince === undefined) this.emit("daemon resumed");
  }

  /// Sent and not bridge-answered (`checkRequests`).
  private checkable(entry: { sentAt?: number; method: string }): boolean {
    return entry.sentAt !== undefined && entry.method !== "_acpmux/status";
  }

  private resetRequestCheck(): void {
    this.requestCheck = undefined;
    this.requestCheckedAt = 0;
    this.requestCheckOff = false;
    this.requestStrikes.clear();
    if (this.requestCheckTimer !== undefined) clearTimeout(this.requestCheckTimer);
    this.requestCheckTimer = undefined;
  }

  /// `REQUEST_CHECK_MS` past oldest send; asked: `DAEMON_PROBE_ANSWER_MS` past last
  /// sign. `settling`: replied, still `pending`.
  private armRequestCheck(settling?: number | string): void {
    if (this.requestCheckTimer !== undefined || this.requestCheckOff || this.closed || this.daemonUnprobed()) return;
    let due: number;
    if (this.requestCheck) {
      due = Math.max(this.requestCheck.at, this.daemonFrameAt) + AcpmuxDirectClient.DAEMON_PROBE_ANSWER_MS;
    } else {
      let oldest = Number.POSITIVE_INFINITY;
      for (const [id, entry] of this.pending) {
        if (id !== settling && this.checkable(entry) && entry.sentAt! < oldest) oldest = entry.sentAt!;
      }
      if (oldest === Number.POSITIVE_INFINITY) return;
      due = Math.max(oldest, this.requestCheckedAt) + AcpmuxDirectClient.REQUEST_CHECK_MS;
    }
    this.requestCheckTimer = setTimeout(
      () => {
        this.requestCheckTimer = undefined;
        this.checkRequests();
      },
      Math.max(0, due - Date.now()),
    );
  }

  /// Asks which requests the daemon runs (`_acpmux/request_state`, off-budget, ordered: each
  /// earlier one is running, answered or lost). Silence for `DAEMON_PROBE_ANSWER_MS` gives up.
  private checkRequests(): void {
    const socket = this.socket;
    if (this.closed || this.requestCheckOff || !socket || socket.readyState !== WebSocket.OPEN) return;
    const now = Date.now();
    const out = this.requestCheck;
    if (out) {
      if (now - Math.max(out.at, this.daemonFrameAt) >= AcpmuxDirectClient.DAEMON_PROBE_ANSWER_MS) {
        this.requestCheck = undefined;
        return this.daemonGone(socket, now);
      }
      return this.armRequestCheck();
    }
    const asked = new Set<number | string>();
    for (const [id, entry] of this.pending) {
      if (this.checkable(entry) && now - entry.sentAt! >= AcpmuxDirectClient.REQUEST_CHECK_MS) asked.add(id);
    }
    for (const id of this.requestStrikes.keys()) if (!this.pending.has(id)) this.requestStrikes.delete(id);
    if (asked.size === 0 || !this.browserMaySend()) {
      this.requestCheckedAt = now;
      return this.armRequestCheck();
    }
    const id = this.nextRequest++;
    const method = "_acpmux/request_state";
    const text = JSON.stringify({ jsonrpc: "2.0", id, method, params: {} });
    this.requestCheck = { id, at: now, asked };
    try {
      this.wire.sent(text, method, id);
      socket.send(text);
    } catch {
      // A send that throws: the answer bound gives the socket up, as for the probe.
    }
    this.armRequestCheck();
  }

  /// `running`/`answered` in page ids; via relay, `relayed`: the only requests judged (host-held
  /// ones, e.g. a confirmation sheet, never). An error turns the check off.
  private requestStateAnswered(message: Reply): void {
    const check = this.requestCheck;
    this.requestCheck = undefined;
    if (this.requestCheckTimer !== undefined) clearTimeout(this.requestCheckTimer);
    this.requestCheckTimer = undefined;
    if (!check) return;
    this.requestCheckedAt = Date.now();
    const result = message.result as { running?: unknown; answered?: unknown; relayed?: unknown } | undefined;
    if (message.error || !result || !Array.isArray(result.running) || !Array.isArray(result.answered)) {
      this.requestCheckOff = true;
      this.wire.lifecycle("request check off", { code: String((message.error?.data as { code?: unknown })?.code) });
      return;
    }
    const running = new Set(result.running);
    const answered = new Set(result.answered);
    const relayed = Array.isArray(result.relayed) ? new Set(result.relayed) : undefined;
    const lost: { id: number | string; method: string }[] = [];
    for (const id of check.asked) {
      const entry = this.pending.get(id);
      if (!entry || entry.sentAt === undefined) {
        this.requestStrikes.delete(id);
        continue;
      }
      if ((relayed && !relayed.has(id)) || running.has(id)) {
        this.requestStrikes.delete(id);
        continue;
      }
      const strikes = (this.requestStrikes.get(id) ?? 0) + 1;
      this.requestStrikes.set(id, strikes);
      const limit = answered.has(id)
        ? AcpmuxDirectClient.REQUEST_ANSWERED_CHECKS
        : AcpmuxDirectClient.REQUEST_LOST_CHECKS;
      if (strikes >= limit) lost.push({ id, method: entry.method });
    }
    const socket = this.socket;
    if (lost.length > 0 && socket) {
      this.wire.lifecycle("request lost", {
        requests: lost.map((request) => `${request.method}#${request.id}`).join(","),
      });
      this.connectionEnded(socket, "request lost");
      try {
        socket.close();
      } catch {
        // Already closing: the pane has left it either way.
      }
      return;
    }
    this.armRequestCheck();
  }

  /// Off-budget probe; any reply proves life (`probeAnswered`). `_acpmux/peers` reaches the
  /// daemon; `_acpmux/status` is bridge-answered.
  private probeDaemon(socket: WebSocket): void {
    if (!this.browserMaySend()) return;
    const id = this.nextRequest++;
    const method = "_acpmux/peers";
    const text = JSON.stringify({ jsonrpc: "2.0", id, method, params: {} });
    this.daemonProbe = { at: Date.now(), id };
    // Daemon owes an answer from here.
    this.daemonWaitingSince ??= this.daemonProbe.at;
    this.emit("waiting: daemon");
    try {
      this.wire.sent(text, method, id);
      socket.send(text);
    } catch {
      // A send that throws leaves the probe unanswered: the answer bound gives the socket up.
    }
  }

  /// Newest turn-opening prompt before a mid-turn `events` page: one small `user_message`
  /// read. Failure leaves it out.
  private async fetchTurnOpener(
    sessionId: string,
    events: EventRecord[],
    hasMore: boolean,
  ): Promise<EventRecord | undefined> {
    const first = events[0];
    if (!hasMore || !first || first.seq <= 1 || startsTurn(first)) return undefined;
    const known = this.turnOpener;
    if (known && known.sessionId === sessionId && known.seq < first.seq) return known;
    try {
      const result = await this.typed("_acpmux/events", {
        sessionId,
        beforeSeq: first.seq,
        // Steers are user_message too; skip them.
        limit: 16,
        kinds: ["user_message"],
      });
      const prompts = records(result?.events);
      const opener = [...prompts].reverse().find(startsTurn);
      return opener ? { ...opener, sessionId: opener.sessionId ?? sessionId } : undefined;
    } catch {
      return undefined;
    }
  }

  /// Attaches `sessionId` plus `reads` (`startAttachReads`) at once; a store chat asks the
  /// hold (no page). `afterSeq` (`ForwardAttach`): records after it.
  private sendAttach(
    sessionId: string,
    generation: number,
    reads: boolean,
    afterSeq?: number,
    guess?: HandshakeGuess,
  ): SentAttach {
    const capabilities = guess ? guess.capabilities : this.capabilities;
    const visible = pageShown();
    const attending = readerHere();
    const hold = this.chatRows.holds(sessionId) ? holdAttach(sessionId, visible, undefined, attending) : undefined;
    // `undefined` would revive the default.
    const plainAsk = (settled: boolean, forward = true) =>
      this.typed(
        "_acpmux/attach",
        plainAttach(sessionId, {
          settled,
          visible,
          attending,
          local: guess ? guess.local : this.localOrigin,
          ...(forward && afterSeq !== undefined && afterSeq > 0
            ? { maxBytes: OPEN_PAGE_BYTES }
            : { maxBytes: FIRST_PAGE_BYTES, limit: FIRST_PAGE_RECORDS }),
          afterSeq: forward ? afterSeq : undefined,
        }),
      );
    // An attach failing over `settled` is retried once without it.
    const plain = () =>
      capabilities?.has(SETTLED_ATTACH_CAPABILITY) && afterSeq === undefined
        ? plainAsk(true).catch((error: unknown) => {
            if (!settledAttachFailed(error)) throw error;
            return plainAsk(false);
          })
        : plainAsk(false);
    const sent: SentAttach = { attaching: Promise.resolve(), hold: !!hold };
    // Host refuses `hold` as malformed (page newer than app): fall to v1, plain attach, no error
    // (Leo's NIGHTLY 2026-11-16: every store chat said "Something went wrong" after a restart).
    // Forward attach refused (relay lacks `afterSeq`, Leo's 2026-11-22 report): newest page, as
    // pre-#47119. A reconnect never shows "cmux blocked opening this chat".
    const attaching = hold
      ? this.typed("_acpmux/attach", hold).catch((error: unknown) => {
          if (!holdAttachRefused(error)) throw error;
          console.warn("agent pane: the host refused the row store's hold; the chat opens on v1", error);
          this.chatRows.holdRefused(sessionId);
          sent.hold = false;
          return plain();
        })
      : afterSeq !== undefined
        ? plainAsk(false).catch((error: unknown) => {
            if (!forwardAttachRefused(error)) throw error;
            this.wire.lifecycle("forward attach refused, asked the newest page", { sessionId, afterSeq });
            return plainAsk(false, false);
          })
        : plain();
    sent.attaching = attaching;
    const out = { sessionId };
    this.attachOut = out;
    const settled = () => {
      if (this.attachOut === out) this.attachOut = undefined;
    };
    this.attaching = attaching.then(
      () => {
        settled();
        if (generation === this.selectionGeneration && this.selectedSessionId === sessionId)
          this.shownToAcpmux = { sessionId, visible, attending };
      },
      () => settled(),
    );
    sent.reads = reads ? this.startAttachReads(sessionId) : undefined;
    return sent;
  }

  /// For a maybe-store chat: switch first (bounded by `OPEN_ANSWER_MS`), then the attach (the
  /// hold if on the store); reads start at once. `hold` is set before `attaching` settles. Dropped
  /// meanwhile: no attach sent.
  private sendAttachAfterSwitch(sessionId: string, generation: number, guess?: HandshakeGuess): SentAttach {
    // With `initialize`: reads await `open`.
    const sent: SentAttach = {
      attaching: Promise.resolve(),
      reads: guess ? undefined : this.startAttachReads(sessionId),
    };
    sent.attaching = this.chatRows
      .choose(sessionId, guess ? guess.capabilities : this.capabilities)
      .catch(() => false)
      .then(() => {
        const shown = generation === this.selectionGeneration && this.selectedSessionId === sessionId;
        if ((sent.dropped && !shown) || sent.missed) {
          sent.unsent = true;
          return undefined;
        }
        const out = this.sendAttach(sessionId, generation, false, undefined, guess);
        sent.hold = out.hold;
        sent.switched = true;
        // v1 fallback clears `out.hold`.
        return out.attaching.then((result: unknown) => {
          sent.hold = out.hold;
          return result;
        });
      });
    return sent;
  }

  /// Permission groups and handoff, read with the attach: each is a round trip, and the chat
  /// waits for them (Leo 2026-10-21, 690 turns: "I LOAD IN AND IT'S A BLACK SCREEN").
  private startAttachReads(sessionId: string): AttachReads {
    this.permissions.select(sessionId);
    if (this.handoffSupported) this.handoff.select(sessionId);
    return {
      permissions: this.permissions.refresh().catch(() => {}),
      handoff: this.handoffSupported
        ? this.handoff.refresh().catch(() => {
            /* No mutation until a recovery read succeeds. */
          })
        : undefined,
    };
  }

  /// The open's attach, asked with the chat list (`open`) when the page holds nothing of the chat
  /// and it isn't known remote (`drawPeerCopy`). Taken (`takeEarly`) or dropped (`dropEarly`) once
  /// the list confirms. An id the daemon lacks fails there, harmlessly.
  private askEarly(guess?: HandshakeGuess): EarlyAttach | undefined {
    const sessionId = this.selectedSessionId;
    // A kept tail needn't wait: the attach lays over it.
    const drawnEarly =
      sessionId !== undefined &&
      this.earlyTail?.sessionId === sessionId &&
      this.earlyTail.generation === this.selectionGeneration;
    if (
      !sessionId ||
      (!drawnEarly && (this.events.length > 0 || this.lastSeq > 0)) ||
      this.peerCopy?.sessionId === sessionId
    )
      return undefined;
    const known = this.sessions.find((session) => session.sessionId === sessionId) ?? keptTail(sessionId)?.summary;
    if (typeof (known as { peer?: unknown } | undefined)?.peer === "string") return undefined;
    const generation = this.selectionGeneration;
    const watch: AttachWatch = { sessionId, seen: new Map() };
    this.attachWatch = watch;
    const switchAsked = this.chatRows.asks(guess ? guess.capabilities : this.capabilities);
    const early: EarlyAttach = {
      sessionId,
      generation,
      watch,
      switchAsked,
      // Store chat: switch now, attach on its answer (decision 289); never waits on the list.
      sent: switchAsked
        ? this.sendAttachAfterSwitch(sessionId, generation, guess)
        : this.sendAttach(sessionId, generation, !guess, undefined, guess),
      live: [],
    };
    // Never awaited: silence its refusal.
    early.sent.attaching.catch(() => undefined);
    this.earlyAttach = early;
    // Draft read rides along (`earlyDraft`); read-only, so safe early.
    const read = this.request("_acpmux/draft_get", { sessionId });
    read.catch(() => undefined);
    this.earlyDraft = { sessionId, socket: this.socket, read, at: Date.now() };
    return early;
  }

  /// Last handshake's origin on a reconnect, else the transport's (local acpmux).
  private guessLocalOrigin(): boolean {
    if (this.hasConnected) return this.localOrigin;
    if (this.host.transport !== "acpmux-websocket") return true;
    try {
      const host = new URL(this.host.endpoint ?? "").hostname.replace(/^\[|\]$/g, "");
      return host === "localhost" || host === "::1" || host.startsWith("127.");
    } catch {
      return false;
    }
  }

  /// Whether the early attach matches what the handshake would ask: same origin, no hold to a
  /// hold-less daemon. A missing settled view isn't a miss (`sendAttach`); an unanswered switch is.
  private guessHeld(early: EarlyAttach, guess: HandshakeGuess): boolean {
    // What the early attach did, not the guess asked again: the handshake may have said since that
    // its daemon serves no chat rows (`ChatSource.surfaces`), and a hold sent before it is then a
    // miss. So is any hold out to a daemon not asked (`sendAttach` holds a chat the store shows).
    const asks = this.chatRows.asks(this.capabilities);
    const sameSwitch = early.switchAsked === asks && (asks || !early.sent.hold);
    const held = this.localOrigin === guess.local && (sameSwitch || (early.sent.switched === true && !early.sent.hold));
    // Hold guessed wrong, or origin missed: leave the store so the next attach is plain.
    if (!held && !sameSwitch) this.chatRows.close();
    return held;
  }

  /// Takes the early attach: earlier records of the chat apply now, in order.
  private takeEarly(early: EarlyAttach): void {
    if (this.earlyAttach === early) this.earlyAttach = undefined;
    for (const event of early.live.splice(0)) this.apply(event);
  }

  /// The early attach isn't the open's (another chat, or a peer re-attach). A chat no longer shown
  /// is detached; one still shown isn't: acpmux keeps one subscription per chat and connection
  /// (server/view.rs `attach`), taken over by the next attach. Live records stay held until it
  /// (`attachWatched`), which discards them; reads restart. `final`: the open ended.
  private dropEarly(early: EarlyAttach, final = false): void {
    if (this.attachWatch === early.watch) this.attachWatch = undefined;
    const shown = early.sessionId === this.selectedSessionId && early.generation === this.selectionGeneration;
    if (!shown) early.sent.dropped = true;
    if (final || !shown) {
      if (this.earlyAttach === early) this.earlyAttach = undefined;
      early.live.length = 0;
    }
    if (early.sessionId !== this.selectedSessionId) {
      // After the attach lands (acpmux runs requests concurrently); skip if chosen again.
      const detach = () => {
        // Unsent attach: nothing to detach.
        if (early.sessionId === this.selectedSessionId || this.closed || early.sent.unsent) return;
        this.detachInBackground(early.sessionId);
      };
      void early.sent.attaching.then(detach, () => undefined);
      return;
    }
    if (final) return;
    // Reselect so reads of the dropped attach are ignored.
    this.permissions.select(undefined);
    this.permissions.select(early.sessionId);
    if (this.handoffSupported) {
      this.handoff.select(undefined);
      this.handoff.select(early.sessionId);
    }
  }

  /// Page events, or none if selection moved. `keptThrough`: kept tail's newest seq
  /// (``drawKeptTail``); a page not continuing it drops it.
  private async attach(
    sessionId: string,
    generation = this.selectionGeneration,
    keptThrough = 0,
    tries = 1,
    early?: EarlyAttach,
    forward?: ForwardAttach,
  ): Promise<EventRecord[]> {
    // Moved on: nothing, watch untouched.
    if (this.selectedSessionId !== sessionId || generation !== this.selectionGeneration) return [];
    // Early watch (`askEarly`).
    const watch: AttachWatch = early?.watch ?? { sessionId, seen: new Map() };
    this.attachWatch = watch;
    const token = this.copyAttaches;
    try {
      return await this.attachWatched(watch, sessionId, generation, keptThrough, tries, early, forward);
    } catch (error) {
      // Row changed session/machine: drop what's drawn; failure handling reads the Mac's copy
      // (`keepPeerCopy`) or fails.
      if (
        token === this.copyAttaches &&
        generation === this.selectionGeneration &&
        this.selectedSessionId === sessionId &&
        strayedFrom(watch)
      )
        this.resetSessionState("attach strayed");
      throw error;
    } finally {
      if (this.attachWatch === watch) this.attachWatch = undefined;
    }
  }

  private async attachWatched(
    watch: AttachWatch,
    sessionId: string,
    generation: number,
    keptThrough: number,
    tries: number,
    early?: EarlyAttach,
    forward?: ForwardAttach,
  ): Promise<EventRecord[]> {
    if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return [];
    // A later attach (`copyAttaches`) decides; this reply then changes nothing.
    const token = this.copyAttaches;
    const current = () =>
      generation === this.selectionGeneration && this.selectedSessionId === sessionId && token === this.copyAttaches;
    // Kept tail or Mac's copy drawn: hold live records until the attach confirms the session.
    if (keptThrough > 0 || this.peerCopy?.sessionId === sessionId) this.copyLive ??= new Map();
    // Rows held at ask; the machine's log was at least there unless it went back since.
    const heldAtAsk = Math.max(this.lastSeq, keptThrough);
    // Rewind count at ask: a rewind found meanwhile repairs once the page is in (`takeRewindOwed`).
    const askedEpoch = this.rewindEpoch;
    // Machine and session the row names at ask time: either may change before the reply.
    const askedRow = this.sessions.find((session) => session.sessionId === sessionId);
    const askedOf = askedRow?.peer;
    const askedGen = askedRow?.createdAt;
    // Early attach preceded the row read: hold it to the row (`recreated`).
    watch.asked = { createdAt: askedGen, peer: askedOf };
    // Peer chats read asks/handoff after the attach (machine may be down). A retry omits
    // `forward`, asking the newest page.
    const sent = early?.sent ?? this.sendAttach(sessionId, generation, typeof askedOf !== "string", forward?.afterSeq);
    // Early live records apply once rows are drawn (`copyLive`); a dropped early attach's
    // don't (`dropEarly`): this page holds them.
    if (early) this.takeEarly(early);
    else if (this.earlyAttach?.sessionId === sessionId) {
      this.earlyAttach.live.length = 0;
      this.earlyAttach = undefined;
    }
    let result;
    try {
      result = await sent.attaching;
    } catch (error) {
      const reason = chatOpenRefusal(error);
      if (!reason || !current()) throw error;
      this.noteMissing(sessionId);
      this.selectedSessionId = undefined;
      this.selectionGeneration += 1;
      this.resetSessionState("attach refused");
      this.openRefusal = reason;
      if (this.host.browserDevice) noteBrowserChatRefusal(reason);
      this.emit();
      return [];
    }
    acpmuxPerf.markLaunch("attachAnswered");
    // Paint the kept tail before the page; live records wait in `copyLive`.
    if (keptThrough > 0) await new Promise<void>((resolve) => afterNextPaint(resolve));
    this.syncView();
    if (!current()) return [];
    // Row now names another session (`createdAt`) or machine than the reply: attach that one.
    // An unchanged row only lags. Every reply, retries too, is checked; a churning row fails.
    const rowNow = this.sessions.find((session) => session.sessionId === sessionId);
    const listedNow = rowNow?.createdAt;
    const replyOf = result?.session?.createdAt;
    const recreated =
      typeof listedNow === "number" && listedNow !== askedGen && typeof replyOf === "number" && replyOf !== listedNow;
    // The row strayed from the asked session/machine (A→B, A→B→A) or the reply's: drop all
    // drawn, attach the listed one.
    const strayed = () => strayedFrom(watch, replyOf);
    const again = () => {
      // l10n-allow: internal retry bound.
      if (tries >= ATTACH_TRIES) throw new Error("the session changed while it was opened");
      // Keep the drawn frame until the retry's page (or the caller's fallback) is in: no empty pane.
      const hold = this.holdSnapshots(SWITCH_HOLD_MS);
      this.resetSessionState("attach retried");
      this.copyLive = new Map();
      return this.attach(sessionId, generation, 0, tries + 1).then(
        (page) => {
          this.releaseSnapshots(hold);
          return page;
        },
        (error: unknown) => {
          this.releaseSnapshotsOnEmit(hold);
          throw error;
        },
      );
    };
    if (strayed()) return again();
    // Early attach whose reply's session or machine differs from the row: drop what it streamed
    // (`takeEarly`).
    if (
      early &&
      ((typeof askedGen === "number" && typeof replyOf === "number" && replyOf !== askedGen) ||
        recreated ||
        rowNow?.peer !== askedOf)
    )
      return again();
    if (recreated || rowNow?.peer !== askedOf) {
      // l10n-allow: internal retry bound.
      if (tries >= ATTACH_TRIES) throw new Error("the session changed while it was opened");
      return this.attach(sessionId, generation, keptThrough, tries + 1);
    }
    this.presence.attached(sessionId, result);
    // A hold has no page (rows/holdKinds.ts): the store draws rows; no v1 page fold.
    if (sent.hold) {
      this.summary = attachedDetail(result);
      if (this.startupAdmission?.sessionId === sessionId) this.startupAdmission = undefined;
      this.lastSeq =
        this.configSeq =
        this.limitsSeq =
        this.usageLimitsSeq =
        this.goalSeq =
          Number(result?.lastSeq) || 0;
      this.commands = commandsFromUpdate(this.summary.availableCommands) ?? this.commands;
      this.attachedGeneration = generation;
      this.attachLandings += 1;
      this.takeCursor(sessionId, result);
      if (!sent.reads) this.startAttachReads(sessionId);
      return [];
    }
    // The first page (`FIRST_PAGE_BYTES`) is byte-cut and starts mid-turn; records before its
    // first whole turn go to the backfill (`firstTurnOnward`). When that page lies wholly after
    // an ended turn (post-turn background/subagent noise), read the turn's end before first paint
    // (`wholeEndedTurn`) so it never draws as running and then folds (cmux#68961). Check
    // synchronously so ordinary attaches add no microtask turn.
    if (
      !forward &&
      pageAfterEndedTurn(
        records(result?.events),
        result?.hasMore === true,
        result?.session?.status === "running" || hostTurnState(result?.session) === "runs",
      )
    ) {
      result = await this.wholeEndedTurn(sessionId, result);
      if (!current()) return [];
    }
    const openRecords = records(result?.events);
    const page = forward ? openRecords : firstTurnOnward(openRecords, result?.hasMore === true);
    const oldest = page.length > 0 ? Math.min(...page.map((event) => event.seq)) : 0;
    // A forward page continues held rows only if read as one, same session, log still past them.
    // Recreated (`createdAt` differs) or truncated (`lastSeq` below cursor): attach newest again.
    // A host ignoring `afterSeq` returns its newest page (a record at/before the cursor, or
    // `hasMore` yet at log end); lay it as such, open() reads the gap. A forward page may skip past
    // `afterSeq + 1`: unasked kinds (remote queue records) are left out.
    if (forward) {
      const lastSeq = typeof result?.lastSeq === "number" ? result.lastSeq : undefined;
      const replyOf = result?.session?.createdAt;
      if (replyOf !== this.rowsGeneration || (lastSeq !== undefined && lastSeq < forward.afterSeq)) {
        this.wire.lifecycle("forward attach fell back", { sessionId, afterSeq: forward.afterSeq, lastSeq });
        return this.attach(sessionId, generation, keptThrough, tries);
      }
      // A forward page more than `BRIDGE_MAX_SEQS` from the log's end, or end unknown, isn't laid:
      // attach newest and read the hole after the open (`open`).
      if (result?.hasMore === true && (lastSeq === undefined || lastSeq > forward.afterSeq + BRIDGE_MAX_SEQS)) {
        this.wire.lifecycle("forward attach too wide", { sessionId, afterSeq: forward.afterSeq, lastSeq });
        return this.attach(sessionId, generation, keptThrough, tries);
      }
      const newest = page.length > 0 ? Math.max(...page.map((event) => event.seq)) : 0;
      if (
        page.some((event) => event.seq <= forward!.afterSeq) ||
        (result?.hasMore === true && lastSeq !== undefined && newest >= lastSeq)
      ) {
        this.wire.lifecycle("forward attach answered the newest page", { sessionId, afterSeq: forward.afterSeq });
        forward = undefined;
      } else {
        forward.laid = true;
        forward.hasMore = result?.hasMore === true;
        forward.lastSeq = lastSeq;
      }
    }
    // Tail and page don't meet (chat outran a page): drop the tail and all it stood behind (history
    // start, fork point, usage); the page alone is the chat, else a hole no older page fills.
    // Same if the session was recreated (`createdAt` differs from the tail's or copy's, peerCopy.ts;
    // held live records are the new session's), a peer chat's rows name no session, or the log went
    // back (`lastSeq` below the rows', same `createdAt`).
    const copy = this.peerCopy?.sessionId === sessionId ? this.peerCopy : undefined;
    const held = [...(this.copyLive?.values() ?? [])];
    this.copyLive = undefined;
    // `pageThrough` (acpmux 5/8+), else `lastSeq`, read after the page.
    const through = result?.pageThrough ?? result?.lastSeq;
    const hostLast = typeof through === "number" ? through : undefined;
    const createdAt = result?.session?.createdAt;
    const drawnThrough = copy?.lastSeq ?? (keptThrough || this.carriedThrough);
    // Lost-client rows (`resumeCarried`): another session only if both name `createdAt` and differ.
    const carriedRows = !copy && keptThrough === 0 && this.carriedThrough > 0;
    this.carriedThrough = 0;
    const row = this.sessions.find((s) => s.sessionId === sessionId);
    const peerChat = typeof row?.peer === "string";
    const drawnOf = copy ? copy.generation : this.drawnGeneration;
    // Rows not proven of the row's current machine (session moved, peer tail of another/none,
    // local chat with a machine's tail): another journal.
    const otherMachine = (peerChat || this.rowsPeer !== undefined) && this.rowsPeer !== row?.peer;
    // Forked rows (forkTail.ts) count only where the page matches: copies renumber.
    const forkThrough = copy ? undefined : this.drawnForkThrough;
    this.drawnForkThrough = undefined;
    const forkStray = forkThrough !== undefined && !sameForkHistory(page, this.events, forkThrough);
    const otherSession =
      drawnThrough > 0 &&
      (forkStray ||
        (copy !== undefined ? copy.peer !== row?.peer : otherMachine) ||
        (!carriedRows && (peerChat || copy !== undefined)
          ? !sameGeneration(drawnOf, createdAt)
          : typeof drawnOf === "number" && typeof createdAt === "number" && drawnOf !== createdAt));
    const replaced =
      otherSession || (drawnThrough > 0 && peerChat && hostLast !== undefined && hostLast < drawnThrough);
    this.drawnGeneration = undefined;
    // Another session: reset all, as a switch; held live records are the new one's.
    if (otherSession) this.resetSessionState("attach: another session");
    this.rowsGeneration = typeof createdAt === "number" ? createdAt : undefined;
    this.rowsPeer = typeof row?.peer === "string" ? row.peer : undefined;
    if (replaced) {
      // Replays repeat seqs: once, in order.
      this.events = held.sort((a, b) => a.seq - b.seq);
      this.lastSeq = this.events.at(-1)?.seq ?? 0;
      this.firstSeq = this.events[0]?.seq;
    }
    // The same session, whose log now ends before rows this pane held when it asked: its machine
    // came back from a hard stop on what it had synced (a Cloud machine's power loss or a disk
    // restored on resume), and its new records reuse the seqs of the ones lost. Those rows go, or
    // the page's records would not replace them and every live one up to the old cursor would be
    // refused as seen; the older rows stay. What came live while this attach was out is read again
    // from the log's end once it is attached (below). On any machine, a chat on this Mac too.
    const logEnd = typeof result?.lastSeq === "number" ? result.lastSeq : hostLast;
    const rewoundTo = !replaced && logEnd !== undefined && heldAtAsk > logEnd ? logEnd : undefined;
    // What the pane held of the journal before the page is merged over it (below): the read back
    // compares to these, since the page's own records would prove its first page synced.
    let rewoundHeld: ReadonlyMap<number, EventRecord> | undefined;
    if (rewoundTo !== undefined) {
      console.warn(`acpmux: the journal of ${sessionId} went back to ${rewoundTo}; the pane held through ${heldAtAsk}`);
      this.events = this.events.filter((event) => event.seq <= rewoundTo);
      this.lastSeq = Math.min(this.lastSeq, rewoundTo);
      for (const [key, gap] of this.gapReads)
        if (gap.sessionId === sessionId && gap.seq > rewoundTo) this.gapReads.delete(key);
      rewoundHeld = heldMapBySeq(this.events);
    }
    if (replaced || (keptThrough > 0 && oldest > keptThrough + 1)) {
      if (!replaced) this.events = this.events.filter((event) => event.seq >= oldest);
      this.turnOpener = undefined;
      this.splits.clear();
      this.historyExhausted = false;
      // Index was for dropped history.
      this.promptIndex?.cancel?.();
      this.promptIndex = undefined;
      this.usageFromSeq = Infinity;
      this.forkedAtSeq = undefined;
      this.usage = undefined;
      // Invalidate in-flight older pages.
      this.historyEpoch += 1;
      // And rail placeholders and gap fills.
      this.clearIndexedHistory();
    } else if (this.promptIndex?.failed) {
      // Clear a prompt-index failure (e.g. pre-connect tail draw) now that attach succeeded.
      this.promptIndex.cancel?.();
      this.promptIndex = undefined;
    }
    // Kept events keep gaps: resume fills that gave up offline (past LAG_RETRY_MS).
    if (this.indexedGaps.length > 0) this.startIndexedGapFill();
    // Reconnect, same session: events stay, open() fills the gap (all kinds, usage). Fresh attach
    // (Infinity): page only. Forward page: usage origin stands; open() reads any later hole.
    if (!forward) {
      const usageFrom = result?.hasMore === true && page.length > 0 ? oldest : 0;
      this.usageFromSeq = Math.min(this.usageFromSeq, usageFrom);
    }
    const detail = attachedDetail(result);
    // An agent lists its commands once, at start, older than the page. acpmux names the newest list
    // (`availableCommands`); only an older acpmux, or a session last run before it kept the list,
    // needs the log read back.
    const keptCommands = page.some((event) => event.kind === COMMANDS_KIND)
      ? undefined
      : commandsFromUpdate(detail.availableCommands);
    if (keptCommands && !this.commandsApplied) {
      this.commands = keptCommands;
      rememberCommands(sessionId, keptCommands);
      this.emit("commands");
    }
    // Read back once this attach is kept: an abandoned attempt is retried under the same
    // generation, so its read could answer for the retry's session.
    const readCommandsThrough =
      !keptCommands &&
      !page.some((event) => event.kind === COMMANDS_KIND) &&
      typeof result?.lastSeq === "number" &&
      result.lastSeq > 0
        ? result.lastSeq
        : undefined;
    this.summary = detail;
    if (this.startupAdmission?.sessionId === sessionId) this.startupAdmission = undefined;
    this.configSeq = Array.isArray(detail.configOptions) && typeof result?.lastSeq === "number" ? result.lastSeq : 0;
    this.limitsSeq = typeof result?.lastSeq === "number" ? result.lastSeq : 0;
    this.usageLimitsSeq = this.limitsSeq;
    this.limitsVersion += 1;
    this.goalSeq = typeof result?.lastSeq === "number" ? result.lastSeq : 0;
    this.queue = [];
    // Permission groups and handoff (`startAttachReads`): asked with the attach, or now for a chat on
    // another machine. Rows don't wait: each client draws when its answer lands (`changed`); a chat
    // read before shows its last groups (`PermissionGroupClient.select`). Waiting cost every cold open the slowest read.
    if (!sent.reads) this.startAttachReads(sessionId);
    // acpmux names the turn's opener with its page; only an older one (or a kept tail drawn first)
    // needs its own read, awaited: the opener is the open's first row, and `fetchOlder` reads from it.
    // A forward page keeps the oldest held turn's opener, not the one acpmux names.
    const served = forward
      ? (this.turnOpener ?? null)
      : servedTurnOpener(result, page, mergeEventRecords(page, this.events), sessionId);
    if (served === undefined) {
      const opener = await this.fetchTurnOpener(
        sessionId,
        mergeEventRecords(page, this.events),
        result?.hasMore === true,
      );
      if (!current()) return [];
      // The row moved on while the read was out: what this attach staged is not the chat's.
      if (strayed() || this.sessions.find((session) => session.sessionId === sessionId)?.peer !== askedOf)
        return again();
      this.turnOpener = opener;
    } else this.turnOpener = served ?? undefined;
    if (readCommandsThrough !== undefined)
      void this.fetchCommands(sessionId, generation, readCommandsThrough).catch(() => {});
    // A rewind that came while the attach was out (a `_acpmux/rewound` held for it, or one a read
    // found): the page may have been read from the journal before it went back, so it proves
    // nothing of the records at or below that end, and holds the lost ones past it. The pane
    // repairs from there once attached (below), comparing to what it held before the page.
    const owedTo = this.takeRewindOwed(sessionId, generation, askedEpoch);
    const repairTo = owedTo === undefined ? rewoundTo : Math.min(owedTo, rewoundTo ?? owedTo);
    const repairHeld =
      repairTo === undefined
        ? undefined
        : (rewoundHeld ?? heldMapBySeq(this.events.filter((event) => event.seq <= repairTo)));
    const view = settledView(result);
    this.settled = view ? { ...view, sessionId, generation } : undefined;
    // A settled view continuing the drawn rows (kept tail, reconnect records) is laid on them like live
    // records: no replay, nothing swapped (cmuxterm-hq#9655 stage 1). Its older records go to older pages.
    // Measured against rows drawn before the attach: a live record landed meanwhile is past them, so the page merges under it and all folds again.
    // Never over a rewound journal or a chat with an unfilled hole: the drawn rows are not contiguous through `lastSeq`.
    const hasHole = this.wholeSeq(sessionId) < this.lastSeq;
    const append =
      replaced || repairTo !== undefined || hasHole
        ? undefined
        : settledAppend(page, drawnThrough, this.events.length > 0 ? this.lastSeq : 0, view);
    if (append) {
      this.events = mergeEventRecords(append, this.events);
      this.sawPrompts(append);
      for (const event of append) {
        this.lastSeq = Math.max(this.lastSeq, event.seq);
        this.reduce(event);
      }
    } else {
      // Merged after the opener's read: live events that landed meanwhile are kept. Over a journal
      // that went back, the page's records are the machine's and win over those held of their seqs.
      this.events =
        repairTo === undefined ? mergeEventRecords(page, this.events) : mergeEventRecords(this.events, page);
      this.sawPrompts(page);
      // A settled page meeting the drawn rows, under live records past them (a switch to a streaming chat):
      // rows through `drawnThrough` are the page's (`settledAppend`), so only the records' turn refolds. A whole
      // refold cost every switch to a working chat (settled-page bench, chat_switch stream).
      const meets =
        !replaced &&
        !hasHole &&
        view !== undefined &&
        drawnThrough > 0 &&
        this.lastSeq > drawnThrough &&
        page.length > 0 &&
        page.reduce((low, event) => Math.min(low, event.seq), Infinity) <= drawnThrough + 1;
      if (meets) this.rebuild(drawnThrough + 1, 0);
      else this.rebuild();
    }
    // acpmux's list is the order; replayed `queued` records give each prompt its whole text.
    const latest = watch.latestSummary;
    const latestIsNew =
      latest !== undefined &&
      (latest.seq === undefined || typeof detail.lastSeq !== "number" || latest.seq >= detail.lastSeq);
    if (latestIsNew) this.summary = { ...this.summary, ...latest.session };
    // An attach whose `settledAppend` was empty left any provisional kept-tail end in place: reopen
    // it if the host now says the turn still runs, else finalize so later records do not drop it.
    if (this.keptTurnEnd) {
      if (hostTurnState(this.summary) === "runs") this.reopenKeptTurn();
      else this.keptTurnEnd = undefined;
    }
    // The page may open a turn whose end it lacks, or miss a running turn's start: the summary
    // says (hostTurnState.ts).
    this.settleTurnWithHost();
    this.queue = mergeQueue(
      this.queue,
      (latestIsNew ? latest?.session.queue : detail.queue) ?? [],
      this.queueAuthors,
      this.queueEdited,
    );
    // A queued prompt older than the page shows its list preview: read its record.
    this.fetchQueueText();
    // acpmux holds nothing older: no more history. A settled page laid on drawn rows left older
    // records to history reads. A forward page's `hasMore` is about records past it.
    const appendSkippedOlder = Boolean(append && page.some((event) => event.seq < (this.firstSeq ?? 0)));
    if (!forward && result?.hasMore === false && !appendSkippedOlder) this.historyExhausted = true;
    this.attachedGeneration = generation;
    this.attachLandings += 1;
    if (repairTo !== undefined) this.applyRewind(sessionId, generation, repairTo, repairHeld);
    this.takeCursor(sessionId, result);
    const pageEnd = page.length > 0 ? Math.max(...page.map((event) => event.seq)) : undefined;
    // Attached while the host hides the stream (`hiddenHole`): the chat is whole through this page.
    if (this.hostHidden && this.hiddenHole?.generation !== generation)
      this.hiddenHole = { sessionId, generation, afterSeq: hostLast ?? pageEnd ?? this.lastSeq };
    // Attached while hidden (`quietHidden`): acpmux omits `session/update` past this page until shown.
    // Prefer `pageThrough` or `pageEnd` over `result.lastSeq` (which may already be past omitted records).
    if (
      this.shownToAcpmux?.sessionId === sessionId &&
      !this.shownToAcpmux.visible &&
      this.quietHiddenHole?.generation !== generation
    )
      this.quietHiddenHole = {
        sessionId,
        generation,
        afterSeq: typeof result?.pageThrough === "number" ? result.pageThrough : (pageEnd ?? this.lastSeq),
      };
    // A lag marker before this reply (`resyncAfterLag`): read from where the page was read, so
    // events dropped after it come back.
    const lagOwed = this.lagOwed;
    if (lagOwed?.sessionId === sessionId && lagOwed.generation === generation) {
      this.lagOwed = undefined;
      void this.permissions.refresh().catch(() => {});
      this.readMissedAfterLag(sessionId, generation, hostLast ?? pageEnd ?? this.lastSeq, 0);
    }
    // The chat's records reached the page: its quiet is watched from here while it works.
    this.chatEventAt = Date.now();
    this.quietChecks = 0;
    this.stopQuietWatch();
    this.armQuietWatch();
    // The machine answered: these rows are its chat, not the Mac's copy.
    this.peerCopy = undefined;
    if (this.copyBack === sessionId) this.copyBack = undefined;
    if (Array.isArray(detail.pending)) {
      // Grouped asks go to the group card only once groups are read; until then they draw as single
      // cards and `dropGroupedAsks` hands them over. An ask the groups on screen already list is the
      // panel's: it never heads the single card's queue, hiding an ungrouped ask.
      const groupsRead = this.permissions.read;
      const groupedIds = new Set(
        this.permissions.state.supported
          ? this.permissions.state.groups.flatMap((group) => group.items.map((item) => item.permissionId))
          : [],
      );
      const asks: AcpmuxPermission[] = detail.pending
        .map((item: any) => permissionFromMessage({ ...item, sessionId }, sessionId))
        .filter(
          (item: AcpmuxPermission | undefined): item is AcpmuxPermission =>
            !!item && !groupedIds.has(item.permissionId) && (!groupsRead || !item.groupId),
        );
      // acpmux lists them unordered: oldest first by asking record (else id, a time-ordered UUIDv7),
      // so the card keeps the ask the replay showed.
      const asked = new Map<string, number>();
      for (const event of this.events)
        if (event.kind === "permission_request" && event.msg?.permissionId)
          asked.set(String(event.msg.permissionId), event.seq);
      const at = (ask: AcpmuxPermission) => asked.get(ask.permissionId) ?? Number.POSITIVE_INFINITY;
      asks.sort((a, b) => at(a) - at(b) || (a.permissionId < b.permissionId ? -1 : 1));
      this.pendingPermission = asks[0];
      this.waitingPermissions = new Map(asks.slice(1).map((item) => [item.permissionId, item]));
    }
    // Command catalogs can fill the attach page. Read bounded history while the prior frame holds,
    // rather than show only the turn opener.
    if (!this.hasTranscriptTail() && this.seqHistoryLeft()) {
      await this.loadOlder();
      if (!current()) return [];
    }
    this.emit("attached");
    // A reconnect's laid forward page adds to held rows: no first page to backfill. Nor does a page laid
    // over rows the pane already holds under it (a revive's carried chat, a kept tail): those are the
    // history the reader saw, and reading under them drew a page of older turns nobody scrolled to
    // (chat-revive-latest-only: Leo, 2026-11-24, "juts show the latest bit").
    const heldUnder = page.length > 0 && (this.events[0]?.seq ?? oldest) < oldest;
    // A page `firstTurnOnward` trimmed left the records before its first turn start to this backfill,
    // however few rows it kept: judged by the kept rows alone, a prompt near the page's end read nothing
    // under it, and a background reply that prompt cut lost its first paragraphs (replyIdempotent).
    const trimmed = page.length < openRecords.length;
    if (!forward?.laid && !heldUnder && (trimmed || appendSkippedOlder || firstPageCut(page)))
      this.backfillOpen(sessionId, generation);
    return page;
  }

  /// An open's first page that lies after an ended turn (`pageAfterEndedTurn`) with that turn's end, and
  /// what came between it and the page, under it, so the first paint draws the turn ended and folded,
  /// never running and then folded. Two small reads, only for such a page: where the newest turn end
  /// before the page is (one record), then the records from a little before it (the turn's reply) up to
  /// the page, within OLDER_PAGE_BYTES. Any miss leaves the page as it came (the backfill brings the end).
  private async wholeEndedTurn(sessionId: string, result: any): Promise<any> {
    const page = records(result?.events);
    if (!pageAfterEndedTurn(page, result?.hasMore === true, result?.session?.status === "running")) return result;
    const first = Math.min(...page.map((event) => event.seq));
    try {
      const ends = await this.typed("_acpmux/events", {
        sessionId,
        beforeSeq: first,
        limit: 1,
        kinds: [...TURN_END_KINDS],
      });
      const end = records(ends?.events).at(-1);
      const opener = result?.turnOpener as EventRecord | null | undefined;
      // No end since the page's turn opened: that turn never ended in the log, nothing to read.
      if (!end || (opener && typeof opener.seq === "number" && end.seq < opener.seq)) return result;
      const from =
        opener && typeof opener.seq === "number"
          ? Math.max(opener.seq - 1, end.seq - FIRST_PAGE_RECORDS)
          : Math.max(0, end.seq - FIRST_PAGE_RECORDS);
      const older = await this.typed("_acpmux/events", {
        sessionId,
        afterSeq: from,
        beforeSeq: first,
        limit: OLDER_PAGE_RECORDS,
        maxBytes: OLDER_PAGE_BYTES,
        kinds: ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])],
      });
      const read = records(older?.events).filter((event) => event.seq < first && event.seq > from);
      // Read newest first: a page cut short of the end still meets the first page, and only lacks the end.
      // A turn start after `end` means `end` closed an earlier turn and the page lies inside a newer, open one.
      if (
        read.length === 0 ||
        !read.some((event) => event.seq === end.seq) ||
        read.some((event) => event.seq > end.seq && startsTurn(event))
      )
        return result;
      return { ...result, events: mergeEventRecords(read, page), hasMore: from > 0 || older?.hasMore === true };
    } catch {
      return result;
    }
  }

  /// Reads the older page under an open's first page (FIRST_PAGE_BYTES) after paint, on an idle main
  /// thread, in the background. One at-rest read (OLDER_REST_PAGE_BYTES); `loadOlder` keeps the reader's place.
  private backfillOpen(sessionId: string, generation: number): void {
    if (!this.seqHistoryLeft()) return;
    const run = () => {
      if (this.closed || this.selectedSessionId !== sessionId || generation !== this.selectionGeneration) return;
      if (!this.seqHistoryLeft()) return;
      this.loadOlder(undefined, false, false).catch(ignore);
    };
    const idle = (globalThis as { requestIdleCallback?: (cb: () => void, o?: { timeout: number }) => number })
      .requestIdleCallback;
    // After two frames (the snapshot renders in its own task, so the first frame can precede its rows),
    // then on idle. With one frame the god chat's backfill folded before its newest row painted (A/B
    // 46151212950: god attach_to_latest p95 109.5 -> 120.2 ms).
    const later = () => (idle ? idle(run, { timeout: BACKFILL_IDLE_MS }) : setTimeout(run, 0));
    if (typeof requestAnimationFrame === "function") requestAnimationFrame(() => requestAnimationFrame(later));
    else setTimeout(later, 0);
  }

  /// A chat opened with nothing drawn (no kept tail, no Mac's copy) uses its listed row as summary
  /// until the attach's detail lands, so anything drawn first shows title, harness, model and folder,
  /// never "New chat". The switch hold is unchanged (agent-pane-switch-frames).
  private seedListedSummary(): void {
    const sessionId = this.selectedSessionId;
    if (!sessionId || this.summary) return;
    const listed = this.sessions.find((session) => session.sessionId === sessionId);
    if (listed) this.summary = { ...listed };
  }

  /// Drops the attach's asks a since-read permission group holds (`permissions`' change).
  private dropGroupedAsks(): void {
    if (!this.pendingPermission && this.waitingPermissions.size === 0) return;
    const grouped = new Set(
      this.permissions.state.groups.flatMap((group) => group.items.map((item) => item.permissionId)),
    );
    if (grouped.size === 0) return;
    const asks = [this.pendingPermission, ...this.waitingPermissions.values()].filter(
      (ask): ask is AcpmuxPermission => !!ask && !grouped.has(ask.permissionId),
    );
    if (asks.length === (this.pendingPermission ? 1 : 0) + this.waitingPermissions.size) return;
    this.pendingPermission = asks[0];
    this.waitingPermissions = new Map(asks.slice(1).map((item) => [item.permissionId, item]));
  }

  /// The listeners `watchSessionCommands` holds, by session.
  private readonly sessionCommandWatchers = new Map<string, Set<() => void>>();

  /// Calls `listener` on each acpmux `session_changed` of kind `commands` for `sessionId`: a deferred
  /// chat whose list the New Tab `/` menu reads (newtab/useSessionCommands.ts). Returns the unsubscribe.
  watchSessionCommands(sessionId: string, listener: () => void): () => void {
    let listeners = this.sessionCommandWatchers.get(sessionId);
    if (!listeners) this.sessionCommandWatchers.set(sessionId, (listeners = new Set()));
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
      if (listeners.size === 0) this.sessionCommandWatchers.delete(sessionId);
    };
  }

  /// Read a deferred chat's commands without selecting or attaching it.
  async sessionCommands(sessionId: string): Promise<SlashCommand[]> {
    // `_acpmux/events` scans oldest-first without `beforeSeq`; the highest safe cursor makes the
    // one-row backwards page the latest publication.
    const result = await this.typed("_acpmux/events", {
      sessionId,
      beforeSeq: Number.MAX_SAFE_INTEGER,
      limit: 1,
      kinds: [COMMANDS_KIND],
    });
    const event = records(result?.events).at(-1);
    return (event && commandsFromUpdate(sessionUpdate(event))) || [];
  }

  /// The newest command list at or before `lastSeq`, unless a live update already arrived.
  private async fetchCommands(sessionId: string, generation: number, lastSeq: number): Promise<void> {
    const epoch = this.rewindEpoch;
    const result = await this.typed("_acpmux/events", {
      sessionId,
      beforeSeq: lastSeq + 1,
      limit: 1,
      kinds: [COMMANDS_KIND],
    });
    // A list read before the journal went back may be one it lost (`rewindEpoch`).
    if (!this.readCurrent(sessionId, generation, epoch) || this.commandsApplied) return;
    const event: EventRecord | undefined = records(result?.events).at(-1);
    const commands = event ? commandsFromUpdate(sessionUpdate(event)) : undefined;
    if (!commands) return;
    this.commands = commands;
    rememberCommands(sessionId, commands);
    this.emit("commands");
  }

  /// A "running" summary from before a turn's end: it names a turn this page saw end, or none while
  /// the pane's last turn ended (acpmux clears `turn` before logging the end and sets status after,
  /// hub/turns.rs), or a paused queue's naming none (failed). Any end path counts. A later turn, or
  /// one acpmux names that this page never saw end, runs.
  private staleRun(summary: Record<string, any>): boolean {
    const turnId = summary.turn?.turnId;
    if (typeof turnId === "string" && turnId) return this.endedTurns.has(turnId);
    return this.turnEndSeen || summary.queuePaused === true;
  }

  /// Whether the status says a turn runs, per ``staleRun``. A non-"running" status after an end
  /// settles it: a later "running" is a new turn's (acpmux lists it before the prompt arrives).
  private summaryRuns(summary: Record<string, any> | undefined): boolean {
    if (summary?.status !== "running") {
      if (summary !== undefined) this.turnEndSeen = false;
      return false;
    }
    return !this.staleRun(summary);
  }

  private sessionChanged(params: SessionChanged): void {
    // Only a purge carries the id alone; other changes carry the whole summary.
    const session = params?.session as SessionSummary | undefined;
    // A new command list for a chat a `/` menu waits on, shown or not.
    if (params?.kind === "commands" && session?.sessionId)
      for (const listener of this.sessionCommandWatchers.get(session.sessionId) ?? []) listener();
    // A hidden page skips other chats' summaries (no entry replace, projection rebuild or render
    // task per busy chat); refreshSessions() catches up on return. The selected chat still updates.
    // Purges, children and a chat waiting to reopen keep their lifecycle work.
    if (
      !pageShown() &&
      session?.sessionId &&
      session.sessionId !== this.selectedSessionId &&
      params?.kind !== "purged" &&
      session.sessionId !== this.missingSession &&
      !this.isStartedChild(session) &&
      !this.offerChildIds().includes(session.sessionId)
    ) {
      this.listChangedWhileHidden = true;
      // Paused, the cursor stays frozen, so the show reads from there; unpaused, it moves past this notice.
      this.pauseListWhileHidden();
      if (!this.sessionPages.paused) this.sessionPages.invalidate();
      // A read-ahead chat ran on: its read is owed until the return refresh lists it (`showChanged`).
      if (this.readAheadAt.has(session.sessionId)) this.readAheadOwed = true;
      return;
    }
    // A change older than the row's list is already in it (acpmux hub/row_log.rs).
    const listSeq = (params as { listSeq?: unknown } | undefined)?.listSeq;
    if (!this.sessionPages.fresh(listSeq)) return;
    if (params?.kind === "purged" && session?.sessionId) {
      this.asks.forget(session.sessionId);
      // Nothing of a chat acpmux dropped is redrawn.
      forgetTail(session.sessionId);
      this.forgetReadAhead(session.sessionId);
      this.sessionPages.purgedSession(session.sessionId, listSeq);
      this.sessions = this.sessions.filter((item) => item.sessionId !== session.sessionId);
      const adopting = this.pendingAdopt;
      if (session.sessionId === this.selectedSessionId && adopting?.shown?.sessionId === session.sessionId) {
        // An adopted chat drawn before its start failed: the pane empties as before the early draw,
        // and the adopt says why (`adoptChat`). No other chat takes its place.
        this.leave();
        adopting.generation = this.selectionGeneration;
        adopting.left = true;
      } else if (session.sessionId === this.selectedSessionId && this.handoff.state.busy !== "discarding")
        this.selectFallbackSession("session purged");
      else this.emit("session purged");
      return;
    }
    if (!session?.sessionId) return;
    this.asks.session(session, typeof params?.kind === "string" ? params.kind : undefined);
    this.sessionPages.changedSession(session, listSeq);
    // Another chat's summary resent unchanged (busy acpmux) changes nothing: no snapshot, no read-ahead.
    // Each redrew the whole pane many times a second (Leo, 2026-11-03: "im at 100% cpu rn"). The pane's chat,
    // the one to reopen and its started chats take every change. Replaced in place so order and other
    // objects stay, which per-session caches key on (`sessionEntryList`).
    const at = this.sessions.findIndex((item) => item.sessionId === session.sessionId);
    if (
      session.sessionId !== this.selectedSessionId &&
      session.sessionId !== this.missingSession &&
      at >= 0 &&
      sameJson(this.sessions[at], session) &&
      !this.offerChildIds().includes(session.sessionId) &&
      !this.isStartedChild(session)
    )
      return;
    const added = at < 0;
    // `asks.session` has seen this change: if the old list was asked, so is the new one, and
    // the next snapshot skips recounting (`emitNow`).
    const asked = this.askedSessions === this.sessions;
    const twice = !added && this.sessions.some((item, index) => index > at && item.sessionId === session.sessionId);
    if (added) this.sessions = [...this.sessions, session];
    else if (twice)
      // A session listed twice (a peer's copy) becomes one row, the changed one.
      this.sessions = [...this.sessions.filter((item) => item.sessionId !== session.sessionId), session];
    else {
      const from = this.sessions;
      this.sessions = from.slice();
      this.sessions[at] = session;
      const replaced = this.sessionsReplaced;
      if (replaced?.to === from) {
        replaced.to = this.sessions;
        replaced.at.push(at);
      } else this.sessionsReplaced = { from, to: this.sessions, at: [at] };
    }
    if (asked) this.askedSessions = this.sessions;
    const watch = this.attachWatch?.sessionId === session.sessionId ? this.attachWatch : undefined;
    watch?.seen.set(`${String(session.createdAt)} ${String(session.peer)}`, {
      createdAt: session.createdAt,
      peer: session.peer,
    });
    const rebuilt = added && this.recheckSenders([session]);
    // A read-ahead chat ran on: reread once the list settles (skip bookkeeping/streaming ticks).
    if (this.shouldRescheduleReadAhead(session)) this.scheduleReadAhead(READ_AHEAD_DELAY_MS);
    if (session.sessionId === this.selectedSessionId) {
      this.retryOwedLagRead();
      // Changes are complete summaries; an older daemon omitting composerStatus means no status items.
      // acpmux leaves `capacityWait` out of a row without a wait: its absence ends the wait (the
      // continuation's model answered), never the old wait kept until the turn ends.
      this.summary = {
        ...this.summary,
        ...session,
        capacityWait: session.capacityWait,
        composerStatus: readComposerStatus(session.composerStatus),
        loopEpisode: session.loopEpisode ?? null,
      };
      // Built when sent, after its record: it settles the folded turn.
      this.settleTurnWithHost();
      // The chat may run now (prompt sent elsewhere) or rest: quiet is watched while it runs.
      this.followQuietWatch();
      // A harness restart or new conversation names a new native root without a rebuild: the fold
      // learns it now, or its children wouldn't repair. Rows already folded under it (or a retired root)
      // are refolded by lineage, as ``learnChatThread`` does.
      if (seedRoots(this.subagents, session)) this.rebuildKeepingLiveState();
      this.learnChatThread();
      // A change without the queue keeps the mapped one.
      if (session.queue) {
        if (watch) watch.latestSummary = { session, seq: typeof params?.seq === "number" ? params.seq : undefined };
        this.queue = mergeQueue(this.queue, session.queue, this.queueAuthors, this.queueEdited);
        this.fetchQueueText();
      }
      // The machine of a chat shown from the Mac's copy is back: read it now (an attach of a recreated
      // session replaces the copy). A row naming another session while down leaves no old copy on screen.
      // An attach of the copy in flight decides itself (`attach`, `keepPeerCopy`); back meanwhile, it
      // rereads on failure (`reattachIfBack`). A session moved machines is another chat.
      const copy = this.peerCopy?.sessionId === session.sessionId ? this.peerCopy : undefined;
      const id = session.sessionId;
      const back = peerBack(session);
      const reading = this.peerCopyReading?.sessionId === id ? this.peerCopyReading : undefined;
      if (copy?.attaching || reading || (!copy && this.attachOut?.sessionId === id)) {
        if (reading) reading.changed = true;
        if (back) this.copyBack = id;
      } else if (copy?.offline && copy.peer !== session.peer) {
        // Read the new machine (once back) only after the old rows are off screen.
        if (back) this.copyBack = id;
        void this.redrawPeerCopy(id);
      } else if (copy?.offline && !sameGeneration(copy.generation, session.createdAt)) {
        // A recreated session: old rows go first, then the machine (once back) is read.
        if (back) this.copyBack = id;
        void this.redrawPeerCopy(id);
      } else if (copy?.offline && back) void this.reattachPeerCopy(id);
      else if (!copy && this.rowMovedOn(session)) void this.reattachMovedRow(id);
    }
    if (this.offerChildIds().includes(session.sessionId) || this.isStartedChild(session))
      this.childChanged(session.sessionId);
    // The tab's chat is listed again (machine connected): it opens, shown or hidden.
    if (this.reopenMissing()) return;
    // The picker lists every session, so others' changes need a snapshot, but a burst draws once next
    // frame, and a hidden pane draws them on show (agent-pane-session-change-coalesce.test.ts).
    if (session.sessionId !== this.selectedSessionId && !pageShown()) {
      this.listChangedWhileHidden = true;
      return;
    }
    // While any renderer chat scrolls (scrollQuiet.ts), other chats' changes wait for rest and draw in
    // one snapshot, so wheel frames stay the scrolled chat's. A New Tab page too.
    if (!rebuilt && !this.following && this.scrollStorm.holdIfScrolling(false, "session changed", false)) return;
    if (!rebuilt && session.sessionId !== this.selectedSessionId && this.holdForScroll()) return;
    // A shown chat draws others' changes at most every OTHER_CHATS_DRAW_MS, never mid-scroll
    // (`drawOtherChats`). Chats it started or offers (App.tsx `spawnedSessions`), the one to reopen, a
    // change rebuilding its rows, and a New Tab page still draw next frame.
    if (
      !rebuilt &&
      this.selectedSessionId !== undefined &&
      session.sessionId !== this.selectedSessionId &&
      session.sessionId !== this.missingSession &&
      session.spawnedBy !== this.selectedSessionId &&
      !this.offerChildIds().includes(session.sessionId)
    )
      return this.drawOtherChats();
    this.emitInFrame("session changed");
  }

  /// Other chats' changes in a shown chat: drawn next frame if none drew in OTHER_CHATS_DRAW_MS and no
  /// scroll, else once both pass. Each redrew the pane and walked the session list (Lawrence,
  /// 2026-11-18: a short chat's scroll dropped frames with much history). A snapshot meanwhile ends the wait (`emitNow`).
  private drawOtherChats(): void {
    if (this.otherChatsDraw !== undefined || this.closed) return;
    // Hidden since: drawn on show, as any hidden pane.
    if (!pageShown()) {
      this.listChangedWhileHidden = true;
      return;
    }
    const now = performance.now();
    this.otherChatsSince ??= now;
    // A never-resting scroll holds them at most SCROLL_HOLD_MAX_MS.
    const scrollWait = Math.min(lastScrollAt() + SCROLL_QUIET_MS, this.otherChatsSince + SCROLL_HOLD_MAX_MS) - now;
    const wait = Math.max(this.otherChatsDrawnAt + OTHER_CHATS_DRAW_MS - now, scrollWait);
    // A timer firing slightly early counts as due.
    if (wait < 1) {
      this.otherChatsDrawnAt = now;
      this.otherChatsSince = undefined;
      if (this.otherChatsOnlyTicked()) return;
      return this.emitInFrame("session changed");
    }
    this.otherChatsDraw = setTimeout(() => {
      this.otherChatsDraw = undefined;
      this.drawOtherChats();
    }, wait);
  }

  /// The pending hold of other chats' changes during a scroll; one at a time.
  private scrollHold?: () => void;
  private readonly scrollStorm = new ScrollStormGate(pageScrollQuiet, (reason) => {
    if (!this.closed) this.emitInFrame(reason);
  });
  private holdForScroll(): boolean {
    if (this.scrollHold) return true;
    const quiet = pageScrollQuiet();
    if (!quiet?.scrolling()) return false;
    this.scrollHold = quiet.afterScroll(() => {
      this.scrollHold = undefined;
      if (!this.closed) this.emitInFrame("session changed");
    });
    return true;
  }

  /// Other chats that only ticked (times, latest words, otherChatsLive.ts) since the last snapshot go
  /// to `onOtherChatsLive` without a draw, unless a reader says the pane shows them (Steer queue, picker
  /// order). Asks still read the new list now.
  private otherChatsOnlyTicked(): boolean {
    const live = this.otherChatsLive;
    const drawn = this.drawnSessions;
    if (!live || !drawn || this.snapshotHold) return false;
    const sessions = this.sessionEntryList();
    if (!onlyOtherChatsTicked(drawn, sessions, this.selectedSessionId)) return false;
    if (!this.fedMode && this.askedSessions !== this.sessions) {
      this.askedSessions = this.sessions;
      this.asks.sessions(this.sessions);
    }
    return !live(sessions);
  }

  /// The pane's reader of other chats' lists between snapshots (otherChatsLive.ts); returns
  /// whether the pane must draw.
  onOtherChatsLive(listener: ((sessions: readonly AcpmuxSessionEntry[]) => boolean) | undefined): void {
    this.otherChatsLive = listener;
  }

  private applyPermission(message: any): void {
    const permission = permissionFromMessage(message, this.selectedSessionId ?? "");
    if (!permission) return;
    // A grouped ask waits for its group card only once groups are read. Before (a peer's read can take
    // seconds) it's the single card, and `dropGroupedAsks` hands it over when the read lands.
    if (permission.groupId && this.permissions.read) {
      this.groupedPermissions.set(permission.permissionId, permission);
      return;
    }
    const shown = this.pendingPermission;
    if (shown?.pending && shown.permissionId !== permission.permissionId) {
      // Another ask is on the card: this one waits (a repeat keeps its place).
      this.waitingPermissions.set(permission.permissionId, permission);
    } else this.pendingPermission = permission;
    this.emit("permission");
  }

  /// The asks behind the shown one, in order, one list kept while unchanged, so the composer hat
  /// (question/hatModel.ts) redraws only when one comes or goes.
  private queuedPermissionsKept: readonly AcpmuxPermission[] = [];
  private queuedPermissions(): readonly AcpmuxPermission[] {
    const now = [...this.waitingPermissions.values()];
    const kept = this.queuedPermissionsKept;
    if (now.length !== kept.length || now.some((each, at) => each !== kept[at])) this.queuedPermissionsKept = now;
    return this.queuedPermissionsKept;
  }

  private nextWaitingPermission(): AcpmuxPermission | undefined {
    const [next] = this.waitingPermissions.values();
    if (next) this.waitingPermissions.delete(next.permissionId);
    return next;
  }

  /// A live event's stamp, to tell the session's clock from this computer's.
  private observeClock(sessionId: unknown, at: unknown): void {
    if (sessionId !== this.selectedSessionId || typeof at !== "number" || !(at > 0)) return;
    const offset = Date.now() - at;
    this.clockOffset = this.clockOffset === undefined ? offset : Math.min(this.clockOffset, offset);
  }

  /// Holds a live record. acpmux sends a streaming call's whole output each update, so a text-only
  /// update drops the prior one's content (else held records grew quadratically). A `rebuild` ends on
  /// the same row: the newest content replaces output, images and diffs; the first record keeps its own.
  /// A replay, which can seek, keeps every one.
  private holdLive(event: EventRecord): void {
    this.events.push(event);
    // A chat on the hold streams page state only, never a row or a turn's end, so no shed ever runs for
    // it: the newest few of each kind stay (`HOLD_RECORDS_PER_KIND`).
    if (event.sessionId && this.replayThrough === undefined && this.chatRows.holds(event.sessionId))
      return this.keepNewestOfKind(event.sessionId, event.kind);
    // A prompt or turn start/end ends prior calls: unfinished ones stop being tracked; a reused id is a new call.
    if (endsStreamedCalls(event)) this.streamedOutputs.clear();
    const callId = this.replayThrough === undefined ? streamedCallKey(event) : undefined;
    if (!callId) return;
    const update = sessionUpdate(event);
    let call = this.streamedOutputs.get(callId);
    // A call's first record is never thinned: a fold from the start makes its row from it.
    if (!call || event.kind === "tool_call") this.streamedOutputs.set(callId, (call = { first: event.seq }));
    else if (textOnlyContent(update)) {
      const before = call.last;
      // Searched from the end: a call's updates are close together.
      for (let index = this.events.length - 2; before !== undefined && index >= 0; index -= 1) {
        const held = this.events[index]!;
        if (held.seq < before) break;
        if (held.seq !== before) continue;
        const heldUpdate = sessionUpdate(held);
        if (held.kind === "tool_call_update" && streamedCallKey(held) === callId && textOnlyContent(heldUpdate))
          this.events[index] = withoutSupersededContent(held, event.seq);
        break;
      }
      call.last = event.seq;
    }
    if (update?.status === "completed" || update?.status === "failed") this.streamedOutputs.delete(callId);
  }

  /// Lets go of the held chat's oldest record of `kind` once more than `HOLD_RECORDS_PER_KIND` are held.
  /// The record just held is the only one over, so one walk from the newest finds the one to drop; another
  /// chat's records of the same kind are never counted or dropped.
  private keepNewestOfKind(sessionId: string, kind: string): void {
    let seen = 0;
    for (let index = this.events.length - 1; index >= 0; index -= 1) {
      const held = this.events[index]!;
      if (held.sessionId !== sessionId || held.kind !== kind || ++seen <= HOLD_RECORDS_PER_KIND) continue;
      this.events.splice(index, 1);
      return;
    }
  }

  /// The newest record the selected chat's stream brought (`streamGap`), whatever the page did with it.
  private streamHeard?: { sessionId: string; generation: number; seq: number };

  /// acpmux names the stream's previous record (`prev`, server `Conn::stream_prev`). Missing ones (dropped
  /// bridge frame, relay) are read from the cursor now, as after a lag (Leo, 2026-11-22: "we need to make sure any
  /// solutions that reloading would help with, we never encounter those classes of bugs in the first place.").
  private streamGap(event: EventRecord): void {
    const sessionId = event.sessionId as string;
    const generation = this.selectionGeneration;
    const before = this.streamHeard;
    const heard = before?.sessionId === sessionId && before.generation === generation ? before.seq : 0;
    this.streamHeard = { sessionId, generation, seq: Math.max(heard, event.seq) };
    const prev = (event as { prev?: unknown }).prev;
    // Before the attach lands its page is the cursor; acpmux's stream restarts every attach.
    if (this.attachedGeneration !== generation || !streamLost(prev, this.lastSeq, heard)) return;
    this.wire.lifecycle("stream gap", { sessionId, after: this.lastSeq, prev });
    this.resyncAfterLag({
      dropped: (prev as number) - this.lastSeq,
      sessionIds: [sessionId],
      afterSeq: this.lastSeq,
      reason: "stream_gap",
    });
  }

  private apply(event: EventRecord): void {
    if (!event?.seq || event.sessionId !== this.selectedSessionId) return;
    this.streamGap(event);
    if (event.sessionId && this.chatRows.holds(event.sessionId) && !holdReads(event)) return;
    acpmuxPerf.recordsTaken("applied", 1, event.seq);
    // The chat's records reach the page: the quiet watch restarts.
    this.chatEventAt = Date.now();
    this.quietChecks = 0;
    if (this.quietTimer === undefined) this.armQuietWatch();
    // Arrived before the open took the list's attach: applied then (`takeEarly`).
    const early = this.earlyAttach;
    if (early && early.sessionId === event.sessionId) {
      early.live.push(event);
      return;
    }
    // Held until the attach says whether the copy drawn is this session's history (`copyLive`).
    this.copyLive?.set(event.seq, event);
    // An offline copy after a failed attach is what the Mac confirmed: later records of that attach
    // aren't shown (`keepPeerCopy`); the next attach reads on from its newest seq.
    const copy = this.peerCopy;
    if (copy?.offline && !copy.attaching && copy.sessionId === event.sessionId && event.seq > copy.lastSeq) return;
    // Scrolled far up with newest records unloaded: the record only moves live state.
    if (this.newerLeft && event.seq > this.newerLeft.after) return this.heardAway(event);
    if (event.seq <= this.lastSeq) {
      this.mergeLate(event);
      return;
    }
    this.holdLive(event);
    this.sawPrompt(event);
    this.lastSeq = event.seq;
    this.firstSeq = this.firstSeq === undefined ? event.seq : Math.min(this.firstSeq, event.seq);
    this.streamGrew = false;
    this.reduce(event);
    // A turn-opening record arms the watch; an ending one stops it (`followQuietWatch`).
    this.followQuietWatch();
    this.noticeRefusal(event);
    // `tool_call_update` waits for a hidden page to show, like text: a busy agent drew a hidden tab up
    // to 20 times a second (Leo, 2026-11-18, "Why should non visible thing even affect the renderer thread anyways?").
    // A new tool call still draws within 50 ms: a subagent's start opens its pane.
    this.emitInFrame(event.kind, this.streamGrew || event.kind === "tool_call_update");
    if (!pageShown() && event.dir === "mux" && event.kind === "turn_result") {
      const turnId = event.msg?.turnId;
      const result = this.rows.get(`summary-${typeof turnId === "string" && turnId ? turnId : event.seq}`);
      // Late/ambiguous terminal events the reducer rejects must not checkpoint a newer turn.
      if (result?.seq === event.seq)
        this.hiddenTurnListener?.({
          sessionId: this.selectedSessionId,
          isWorking: this.workingNow(),
          turnsEnded: this.turnsEnded,
          completedSeq: event.seq,
        });
    }
    if (event.dir === "mux" && event.kind === "turn_result" && event.sessionId) {
      this.checkFinishedTurn(event.sessionId, event.seq);
      this.shedAfterFold();
    } else if (
      this.events.length > HELD_RECORDS &&
      this.events.length >= this.shedRetryAt &&
      this.turnRunning() &&
      !(this.turnOpenedSeq !== undefined && event.seq - this.turnOpenedSeq <= HELD_KEPT)
    ) {
      // A never-ending turn (a coordinator's) sheds by count once over `HELD_KEPT`; shorter ones shed at
      // `turn_result`. A refused shed (scrolled up, paging, a gap) retries `HELD_RETRY` records later: O(1) a record.
      this.shedOlderHeld();
      if (this.events.length > HELD_RECORDS) this.shedRetryAt = this.events.length + HELD_RETRY;
    }
  }

  /// A live record at or below the newest folded seq. Held: duplicate, dropped. Not held (overtaken or
  /// resent after loss): inserted and its turn on refolded, as `repairTurns` does, matching in-order delivery;
  /// dropping it lost a prompt or chunk for the turn (test/transcript-delivery-property.test.ts). Older than
  /// all held: an unloaded page, read on scroll up.
  private mergeLate(event: EventRecord): void {
    if (this.replayThrough !== undefined) return;
    const oldest = this.events[0]?.seq;
    if (oldest === undefined || event.seq < oldest) return;
    if (this.events[firstHeldFrom(this.events, event.seq)]?.seq === event.seq) return;
    mergeIntoHeld(this.events, [event]);
    this.sawPrompt(event);
    this.rebuildKeepingLiveState(event.seq - 1);
    this.emit("connected");
  }

  /// The pane's transcript follows its latest row, or the reader scrolled away (VirtualTranscript `following`).
  setFollowing(following: boolean): void {
    this.following = following;
    if (following) this.scrollStorm.flushNow();
    // Scrolled up in a chat with drawn rows: records after the last followed one are new
    // (`placeScrolledSince`). A chat still opening has no place.
    const sessionId = this.selectedSessionId;
    if (
      following ||
      !sessionId ||
      this.replayThrough !== undefined ||
      this.attachedGeneration !== this.selectionGeneration
    )
      this.scrolledFrom = undefined;
    else this.scrolledFrom ??= { sessionId, seq: this.lastSeq };
    if (!following) this.shedFollowingGeneration = undefined;
  }

  /// Seq last followed before scrolling up.
  private scrolledFrom?: { sessionId: string; seq: number };
  /// After scrolling up, "New" marks the last followed record once a message follows (Leo, 2026-11-15,
  /// "157 new messages" rule), unless a line is drawn; it stays until another chat is selected
  /// (design/transcript-overlays.md). Once per scroll; never moves the view (`lands` unset).
  private placeScrolledSince(): void {
    const from = this.scrolledFrom;
    if (!from || from.sessionId !== this.selectedSessionId || this.lastSeq <= from.seq) return;
    if (this.since?.sessionId === from.sessionId && this.rows.has(SINCE_DIVIDER)) {
      this.scrolledFrom = undefined;
      return;
    }
    // Leo, 2026-11-25: "dont mark it as new if it's still going": mid-turn only others'
    // messages place the line; the turn's end places it.
    const news = this.turnRunning() ? isOthersNews : isNews;
    const rows = this.rows.sorted();
    let message = false;
    for (let index = rows.length - 1; index >= 0 && !message; index -= 1) {
      const row = rows[index]!;
      if (this.rows.orderOf(row.id) <= from.seq) break;
      message = news(row);
    }
    if (!message) return;
    this.scrolledFrom = undefined;
    this.since = { sessionId: from.sessionId, seq: from.seq, turns: 0, inPlace: true };
    this.syncView();
  }

  /// Oldest row drawn while following (VirtualTranscript), or null; `shedOlderHeld` sheds only below it.
  setKeepFrom(rowId: string | null, at?: number): void {
    this.keepFromRow = rowId ?? undefined;
    this.keepFromAt = rowId === null ? undefined : at;
    // The view drew past a turn's end: shed now, below the row it shows over the fold.
    if (rowId !== null && this.foldShed !== undefined) this.runFoldShed();
  }

  /// How long a turn's end waits for the view to say what it draws over the fold (`setKeepFrom`) before it
  /// sheds anyway: a view whose top row did not change says nothing.
  private static readonly FOLD_SHED_MS = 250;

  /// A turn's end sheds (`shedOlderHeld`) once the view has drawn its fold. Shed at the record, the cut kept from
  /// the row the view showed inside the running turn; the fold then drew the turn's held records in a few rows and
  /// the view reached above them into shed history, bare until a page came back
  /// (https://github.com/manaflow-ai/cmux/issues/73317). No view keeping rows (hidden, a test's client): at once.
  /// Held history that holds no turn before the one that ended (the turns before it let go of while it ran, the
  /// view's top inside it) draws nothing over the fold: the page above is read now, not once the view finds the
  /// band bare.
  private shedAfterFold(): void {
    const opened = this.endedTurnPrompt();
    if (opened !== undefined && opened > 1 && this.seqHistoryLeft())
      // Through the record before its prompt: the turn above it, not only the turn's own steps.
      void this.loadOlder(opened - 1, true).catch(() => {
        // The view asks again when it finds its top bare (VirtualTranscript `checkOlder`).
      });
    if (this.keepFromRow === undefined) return this.shedOlderHeld();
    if (this.foldShed !== undefined) return;
    this.foldShed = setTimeout(() => this.runFoldShed(), AcpmuxDirectClient.FOLD_SHED_MS);
  }

  /// The seq of the prompt that opened the turn that just ended, when no turn before it is held: its own
  /// prompt is the oldest held turn start, or the held records start inside it (`turnOpener`). Else undefined.
  private endedTurnPrompt(): number | undefined {
    let starts = 0;
    let newest: number | undefined;
    for (let index = this.events.length - 1; index >= 0 && starts < 2; index -= 1) {
      const event = this.events[index]!;
      if (!startsTurn(event) || !endsTurnBefore(this.events, index)) continue;
      starts += 1;
      newest ??= event.seq;
    }
    if (starts >= 2) return undefined;
    const opener = this.turnOpener;
    if (newest === undefined) return opener && opener.sessionId === this.selectedSessionId ? opener.seq : undefined;
    return newest;
  }

  private runFoldShed(): void {
    clearTimeout(this.foldShed);
    this.foldShed = undefined;
    if (!this.closed) this.shedOlderHeld();
  }

  /// Past `HELD_RECORDS`, an open chat sheds its oldest records so memory and per-update work stay flat
  /// (Leo, 2026-11-12: "even if a chat is long, there should be no percievable difference";
  /// bench/transcript-replay.bench.ts god log: 4.4x heap, 2.1-2.4x work per token). Runs at turn end while
  /// following with no paging, replay or held snapshot under way, and at turn start (`rebuildCut`, keeping a
  /// running subagent whole). Shed rows reload as older pages (`loadOlder`). Drops in place (`dropHeldRun`),
  /// O(what leaves), at most once per `HELD_KEPT` records, so typing never waits on a refold (19-39 ms at
  /// 1,500 rows, composer-typing bench).
  private shedOlderHeld(): void {
    if (this.events.length <= HELD_RECORDS || !this.following || this.newerLeft) return;
    if (this.replayThrough !== undefined || this.loadingOlder || this.snapshotHold) return;
    if (this.indexedPlaceholders?.size || this.indexedGaps.length > 0) return;
    // Native history (seq<1) uses `fetchNativeOlder`.
    if ((this.events[0]?.seq ?? 1) < 1) return;
    // A running subagent keeps its turn whole unless older than the newest `HELD_RECORDS`; one
    // never ended (lost record, restarted harness) pinned the cut forever.
    const oldestKept = this.events[this.events.length - HELD_RECORDS]?.at ?? -Infinity;
    let openSince = Infinity;
    for (const agent of this.subagents.all())
      if (agent.state === "running" && agent.startedAt >= oldestKept) openSince = Math.min(openSince, agent.startedAt);
    let pick = this.pickShedCut(openSince);
    // A long call (build, test, watcher) and its streaming reply span every cut, pinning it at turn start
    // (shed once in 20,000 records, then held 29,216, typing bench). `planSplits` keeps such rows across
    // the cut: old output lines leave, a reply keeps its text.
    let plans: Map<string, HeldSplit> | undefined;
    if (this.events.length - pick.cut > HELD_RECORDS) {
      const known = new Map<string, boolean>();
      const splittable = (id: string) => {
        let can = known.get(id);
        if (can === undefined) known.set(id, (can = this.splittable(id)));
        return can;
      };
      const split = this.pickShedCut(openSince, splittable);
      if (split.cut > pick.cut) {
        plans = this.planSplits(split.cut, splittable);
        if (plans) pick = split;
      }
    }
    const { cut, opener } = pick;
    if (cut <= 0) return;
    this.shedRetryAt = 0;
    const kept = plans ?? new Map<string, HeldSplit>();
    // `holdLive` still tracks a kept call's output.
    const keys = new Set<string | undefined>();
    for (const split of kept.values()) if (split.kind === "tool") keys.add(streamedCallKey(split.aside[0]!));
    const outputs = [...this.streamedOutputs].filter(([key]) => keys.has(key));
    // Mid-turn pages draw the opener first.
    const openerSeq = opener?.seq;
    // Leaving prompts stay on the rail (`shownEarlierPrompts`, cf. `shedWindowTop`); count-only
    // remounted 56-104 entries at 6,000 rows (composer-typing --probe).
    this.shedHeld(this.promptsHeldIn(-Infinity, this.events[cut]!.seq).filter((head) => head.seq !== openerSeq));
    this.dropHeldRun(
      0,
      cut,
      (row) => kept.has(row.id) || (openerSeq !== undefined && this.rows.orderOf(row.id) === openerSeq),
    );
    for (const [key, output] of outputs) if (!this.streamedOutputs.has(key)) this.streamedOutputs.set(key, output);
    this.keepSplits(kept);
    this.historyExhausted = false;
    this.turnOpener = opener;
    // In-flight older pages read shed history.
    this.historyEpoch += 1;
    this.cancelOlderPaging();
    this.shedFollowingGeneration = this.selectionGeneration;
  }

  /// Shed cut and the prompt kept rows open under: a turn start within budget (`rebuildCut`), else inside
  /// the newest turn (`midTurnCut`), moved back until no row or subagent spans it, so nothing refolds.
  /// `split`: rows kept across the cut (`planSplits`), which don't move it.
  private pickShedCut(openSince: number, split?: (id: string) => boolean): { cut: number; opener?: EventRecord } {
    const spanningFrom = (seq: number) => {
      if (!split) return this.rows.spanningFrom(seq);
      let from = Infinity;
      for (const [id, order] of this.rows.spanningRows(seq)) if (!split(id)) from = Math.min(from, order);
      return from;
    };
    let cut = rebuildCut(this.events, Infinity, openSince, HELD_KEPT);
    // No turn start in budget: cut inside the newest turn under its prompt (`turnOpener`);
    // failing that, the turn-start cut stays.
    let opener: EventRecord | undefined;
    if (this.events.length - cut > HELD_RECORDS) {
      const inside = midTurnCut(this.events, HELD_KEPT, openSince, spanningFrom);
      if (inside > cut) {
        cut = inside;
        opener = this.openerBefore(cut);
      }
    }
    const chosen = cut;
    const unspanned = (at: number) =>
      spanCut(this.events, at, (seq) => {
        let from = spanningFrom(seq);
        for (const [id, first] of this.subagentFirstSeen)
          if (first < seq && (this.subagentLastSeen.get(id) ?? -Infinity) >= seq) from = Math.min(from, first);
        return from;
      });
    cut = unspanned(cut);
    // Never above the view's oldest row (`setKeepFrom`): cutting past it left under a screen, the view reread
    // it and the next record shed it again (~7/s at 60 chunks, 2,000 lines/s). Within `HELD_IN_VIEW` extra records;
    // past that the count cuts, so a running turn's rows (a never-ending coordinator's prompt at the view's top,
    // its steps folded under it) keep memory flat. A row of a turn that ended is kept however many records it
    // holds while the turn after it is young: that turn's "Worked for" fold draws thousands of records in a few
    // rows, and a count cut under it left the view bare above them until a page came back
    // (https://github.com/manaflow-ai/cmux/issues/73317). It no longer grows, and the next shed cuts below where
    // the view moved. keepAt: held index of the view row's oldest record; rows with no id (fold, date line,
    // header, turns.ts) match by start time; a row matched by neither keeps nothing (the count cuts).
    const keepAt = this.keepFromRow === undefined ? undefined : this.keepFromIndex(this.keepFromRow, this.keepFromAt);
    if (keepAt !== undefined && cut > 0 && keepAt < cut) {
      const kept = unspanned(keepAt);
      const running =
        this.turnRunning() && this.turnOpenedSeq !== undefined
          ? firstHeldFrom(this.events, this.turnOpenedSeq)
          : this.events.length;
      const ended = kept < running && this.events.length - running <= HELD_RECORDS;
      if (ended || cut - kept <= HELD_IN_VIEW) cut = kept;
    }
    // Moved: clean turn start, else its prompt opens.
    if (cut > 0 && cut !== chosen)
      opener = startsTurn(this.events[cut]!) && endsTurnBefore(this.events, cut) ? undefined : this.openerBefore(cut);
    return { cut, opener };
  }

  /// Newest turn start before `cut`, else held opener.
  private openerBefore(cut: number): EventRecord | undefined {
    for (let index = cut - 1; index >= 0; index -= 1) if (startsTurn(this.events[index]!)) return this.events[index];
    return this.turnOpener;
  }

  /// Row `id`'s record `seq`: held or in `splits`.
  private madeBy(id: string, seq: number): EventRecord | undefined {
    const held = this.events[firstHeldFrom(this.events, seq)];
    if (held?.seq === seq) return held;
    return this.splits.get(id)?.aside.find((event) => event.seq === seq);
  }

  /// Row `id` can span a shed cut (`planSplits`): a tool call's row, or the streaming reply.
  private splittable(id: string): boolean {
    const row = this.rows.get(id);
    if (!row) return false;
    const made = this.madeBy(id, this.rows.orderOf(id));
    if (!made) return false;
    if (row.kind === "assistant") return id === this.streamingAssistant && made.kind === "agent_message_chunk";
    const tool = row.kind === "activity" && row.items?.length === 1 ? row.items[0]!.tool : undefined;
    return (
      tool !== undefined &&
      made.kind === "tool_call" &&
      sessionUpdate(made)?.toolCallId === tool.id &&
      this.toolRows.get(tool.id) === id
    );
  }

  /// How a shed at `cut` keeps each row, or undefined. A call sets aside its opener and newest output
  /// (acpmux resends it whole); streamed `_meta.terminal_output` lines leave. A reply's first chunk
  /// keeps its pre-cut text.
  private planSplits(cut: number, splittable: (id: string) => boolean): Map<string, HeldSplit> | undefined {
    const cutSeq = this.events[cut]!.seq;
    const plans = new Map<string, HeldSplit>();
    for (const id of this.rows.spanningRows(cutSeq).keys()) {
      if (!splittable(id)) return undefined;
      const row = this.rows.get(id)!;
      const made = this.madeBy(id, this.rows.orderOf(id))!;
      const prior = this.splits.get(id);
      if (row.kind === "assistant") {
        // Post-cut text; first chunk holds the rest.
        const messageId = this.streamingAssistantMessageId;
        let after = 0;
        for (let index = cut; index < this.events.length; index += 1) {
          const event = this.events[index]!;
          const update = event.kind === "agent_message_chunk" ? sessionUpdate(event) : undefined;
          if (!update || (messageId !== undefined && update.messageId !== undefined && update.messageId !== messageId))
            continue;
          after += textFromContent(update.content).length;
        }
        const text = row.text ?? "";
        if (after > text.length) return undefined;
        const params = made.msg.params;
        const first: EventRecord = {
          ...made,
          msg: {
            ...made.msg,
            params: {
              ...params,
              update: { ...params.update, content: { type: "text", text: text.slice(0, text.length - after) } },
            },
          },
        };
        plans.set(id, { kind: "reply", aside: [first] });
        continue;
      }
      const callId = row.items![0]!.tool!.id;
      const key = streamedCallKey(made);
      let earlier = prior?.kind === "tool" && prior.earlier;
      for (let index = 0; index < cut && !earlier; index += 1) {
        const event = this.events[index]!;
        if (
          event !== made &&
          streamedCallKey(event) === key &&
          typeof sessionUpdate(event)?._meta?.terminal_output?.data === "string"
        )
          earlier = true;
      }
      // Newest output if none after cut.
      let whole: EventRecord | undefined;
      for (let index = this.events.length - 1; index >= 0 && !whole; index -= 1) {
        const event = this.events[index]!;
        if (streamedCallKey(event) === key && sessionUpdate(event)?.content !== undefined) whole = event;
      }
      whole ??= prior?.aside.find((event) => event !== made && sessionUpdate(event)?.content !== undefined);
      const aside = [made];
      if (whole && whole !== made && whole.seq < cutSeq) aside.push(whole);
      plans.set(id, { kind: "tool", callId, aside, earlier });
    }
    return plans;
  }

  /// Kept rows become held splits; a call that lost old lines draws as a fold would, marked cut
  /// (`earlierOutput`, Shell's "…").
  private keepSplits(kept: Map<string, HeldSplit>): void {
    this.splits = kept;
    const current = this.rows.current;
    // Not a record's write: no record is being reduced.
    this.rows.current = undefined;
    try {
      for (const [id, split] of kept) {
        if (split.kind !== "tool" || !split.earlier) continue;
        const opening = split.aside[0]!;
        this.earlierOutputOpeners.add(opening);
        const row = this.rows.get(id);
        const item = row?.items?.[0];
        if (!row || !item?.tool) continue;
        const key = streamedCallKey(opening);
        let folded: AcpmuxActivity | undefined;
        for (const event of [...split.aside, ...this.events.filter((held) => streamedCallKey(held) === key)]) {
          const update = sessionUpdate(event);
          folded = mergeToolItem(folded, update, split.callId, textFromContent(update?.content), event.at);
        }
        const output = folded?.tool?.output;
        if (output === item.tool.output && item.tool.earlierOutput) continue;
        this.rows.set(id, {
          ...row,
          version: row.version + 1,
          items: [{ ...item, tool: { ...item.tool, output, earlierOutput: true } }],
        });
      }
    } finally {
      this.rows.current = current;
    }
  }

  /// Held index to keep from for `rowId`: its oldest record, else first at/after `at`, else undefined (no
  /// held record says where it is).
  private keepFromIndex(rowId: string, at: number | undefined): number | undefined {
    const seq = this.rows.orderOf(rowId);
    if (seq !== Infinity) return firstHeldFrom(this.events, seq);
    if (at === undefined) return undefined;
    const index = this.events.findIndex((event) => event.at >= at);
    return index < 0 ? undefined : index;
  }

  /// Drops held `events[start, end)` (a run at either end) and rows only they drew, in place: no refold;
  /// remaining rows keep objects, order and lookups (`OrderedRows.dropMade`). Caller picks a run no row or
  /// subagent spans (`spanningFrom`, `subagentFirstSeen`/`subagentLastSeen`), so the result equals a
  /// rebuild; `keepRow` keeps run rows a rebuild draws too (a mid-turn page's prompt, `turnOpener`). Lookups
  /// of dropped rows (call, message, steer, offer, reaction) and run-only subagents go too. O(what leaves)
  /// plus re-indexing later rows; used by `shedOlderHeld` and newest-end sheds.
  private dropHeldRun(start: number, end: number, keepRow: (row: AcpmuxRow) => boolean = () => false): void {
    const held = this.events.length;
    if (start < 0 || end > held || start >= end || (start !== 0 && end !== held)) return;
    const older = start === 0;
    const from = older ? -Infinity : this.events[start]!.seq;
    // Rows between records go with the older.
    const before = end === held ? Infinity : this.events[end]!.seq;
    const gone = this.rows.dropMade(from, before, keepRow);
    if (older) this.events = this.events.slice(end);
    else this.events.length = start;
    if (older) this.firstSeq = this.events[0]?.seq;
    const inRun = (seq: number) => seq >= from && seq < before;
    // What found a row that left.
    if (gone.size > 0) {
      for (const map of [this.toolRows, this.steerRows, this.inboxClaimRows, this.offerRows])
        for (const [key, rowId] of map) if (gone.has(rowId)) map.delete(key);
      for (const map of [this.messageRows, this.sourceLines])
        for (const [key, rowIds] of map) {
          const kept = rowIds.filter((rowId) => !gone.has(rowId));
          if (kept.length === 0) map.delete(key);
          else if (kept.length !== rowIds.length) map.set(key, kept);
        }
      for (const [key, reaction] of this.reactions)
        if (reaction.row !== undefined && gone.has(reaction.row)) this.reactions.delete(key);
      for (const rowId of gone) {
        this.toolRowScopes.delete(rowId);
        this.replyChunkSeq.delete(rowId);
        for (const chunk of this.replyChunks.get(rowId) ?? []) this.chunkSeqRow.delete(chunk.seq);
        this.replyChunks.delete(rowId);
        this.supersededRowIds.delete(rowId);
        this.runChangeRows.delete(rowId);
        this.compactionHeardAt.delete(rowId);
      }
      const left = (rowId: string | undefined) => rowId !== undefined && gone.has(rowId);
      if (left(this.lastReplyRow)) this.lastReplyRow = undefined;
      if (left(this.streamingAssistant)) {
        this.streamingAssistant = undefined;
        this.streamingAssistantMessageId = undefined;
      }
      if (left(this.streamingActivity)) this.streamingActivity = undefined;
      if (left(this.streamingSegment?.row)) this.streamingSegment = undefined;
      if (left(this.pausedReply?.row)) this.pausedReply = undefined;
      if (left(this.lastNamedReply?.row)) this.lastNamedReply = undefined;
      if (left(this.lastUnanswered?.rowId)) this.lastUnanswered = undefined;
    }
    this.runChanges = this.runChanges.filter((change) => !inRun(change.seq));
    for (const [callId, output] of this.streamedOutputs)
      if (inRun(output.first) && inRun(output.last ?? output.first)) this.streamedOutputs.delete(callId);
    // Subagents only the run named.
    const forgotten = new Set<string>();
    for (const [id, first] of this.subagentFirstSeen) {
      const last = this.subagentLastSeen.get(id) ?? first;
      if (inRun(first) && inRun(last)) {
        forgotten.add(id);
        this.subagentFirstSeen.delete(id);
        this.subagentLastSeen.delete(id);
      }
    }
    this.subagents.forget(forgotten);
    const frozen = this.frozenSubagentViews;
    if (frozen && [...forgotten].some((id) => id in frozen)) {
      const kept = { ...frozen };
      for (const id of forgotten) delete kept[id];
      this.frozenSubagentViews = kept;
    }
  }

  /// Deep-copies `keys` (`FOLD_TURN_KEYS`/`FOLD_LIVE_KEYS`): a rebuild clears some in place.
  private foldFields(keys: readonly string[]): Record<string, unknown> {
    const self = this as unknown as Record<string, unknown>;
    const held: Record<string, unknown> = {};
    for (const key of keys) {
      const value = self[key];
      held[key] =
        value instanceof Map
          ? new Map(value)
          : value instanceof Set
            ? new Set(value)
            : Array.isArray(value)
              ? [...value]
              : value;
    }
    return held;
  }

  /// Turn fields as a clean turn-start cut leaves them.
  private betweenTurns(): Record<string, unknown> {
    const subagents = new SubagentFold(this.subagentStops);
    seedRoots(subagents, this.summary);
    return {
      turnOpen: false,
      turnOpenedSeq: undefined,
      turnStartedAtMs: undefined,
      turnModelHeardAtMs: undefined,
      turnPromptAtMs: undefined,
      turnPrompt: undefined,
      turnCompacts: false,
      turnTokens: undefined,
      turnTokenSplit: undefined,
      runningTurnId: undefined,
      lastReplyRow: undefined,
      streamingAssistant: undefined,
      streamingAssistantMessageId: undefined,
      streamingSegment: undefined,
      assistantCut: false,
      personCut: false,
      lastNamedReply: undefined,
      streamingActivity: undefined,
      messageRows: new Map(),
      toolRows: new Map(),
      toolRowScopes: new Map(),
      currentToolScope: undefined,
      planCalls: new Set(),
      subagents,
      groupedPermissions: new Map(),
      openQuestions: new Set(),
      heldEdits: new Set(),
      compactionHeardAt: new Map(),
      interrupting: undefined,
      awaiting: undefined,
      stoppingTurn: undefined,
      lateSteers: [],
      waitingSteers: [],
      bgDoneTurns: new Map(),
    };
  }

  /// `spanCut`: where spans at `seq` begin.
  private spanningAt(seq: number): number {
    let from = this.rows.spanningFrom(seq);
    for (const [id, first] of this.subagentFirstSeen)
      if (first < seq && (this.subagentLastSeen.get(id) ?? -Infinity) >= seq) from = Math.min(from, first);
    return from;
  }

  /// Held indices of the view's oldest and newest rows' records; undefined if unknown, following, or no own row.
  private readerHeldRange(): { first: number; last: number } | undefined {
    const view = this.readerView?.();
    if (!view || view.length === 0) return undefined;
    let first = Infinity;
    let last = -1;
    for (const id of view) {
      const order = this.rows.orderOf(id);
      if (!Number.isFinite(order)) continue;
      const at = heldAtOrBefore(this.events, order);
      if (at < 0) continue;
      first = Math.min(first, at);
      last = Math.max(last, at);
    }
    return last < 0 ? undefined : { first, last };
  }

  /// Keeps `heads` (a shed's prompts) on the rail as earlier ones (`shownEarlierPrompts`): a seq already kept keeps its
  /// head, with this one's reply when it had none (`PromptHeads.merged`).
  private shedHeld(heads: readonly InternalPromptHead[]): void {
    if (heads.length > 0) {
      const incoming = dedupPromptHeadsByPromptId(heads);
      const omitSeqs = new Set<number>();
      for (const head of incoming) {
        if (!head.promptId) continue;
        const priorSeq = this.shedSteerByPromptId.get(head.promptId);
        if (priorSeq !== undefined && priorSeq !== head.seq) {
          omitSeqs.add(priorSeq);
          this.shedSteerByPromptId.delete(head.promptId);
        }
      }
      const base = omitSeqs.size > 0 ? omitPromptSeqs(this.shedPrompts, omitSeqs) : this.shedPrompts;
      const incomingSteers = new Set<string>();
      for (const head of incoming) if (head.steer && head.promptId) incomingSteers.add(head.promptId);
      this.shedPrompts = mergeWithoutDuplicateSteers(base, incoming, incomingSteers, -Infinity, Infinity);
      for (const head of incoming) {
        if (head.steer && head.promptId && PromptHeads.indexOfSeq(this.shedPrompts, head.seq) >= 0) {
          this.shedSteerByPromptId.set(head.promptId, head.seq);
        }
      }
    }
    this.shedPromptsVersion += 1;
  }

  /// Prompts from held records in [from, before) for rail ticks once shed (promptHeads.ts).
  private promptsHeldIn(from: number, before: number): InternalPromptHead[] {
    const prompts: InternalPromptHead[] = [];
    // Last prompt, until its reply head (minimapTurns).
    let open: InternalPromptHead | undefined;
    for (const row of this.rows.rowsFrom(from)) {
      if (this.rows.orderOf(row.id) >= before) continue;
      if (open && row.kind === "assistant" && row.text) {
        open.reply = String(row.text).slice(0, REPLY_HEAD_CHARS);
        open = undefined;
        continue;
      }
      if (row.kind !== "user" || !/^user-\d+$/.test(row.id)) continue;
      open = {
        seq: Number(row.id.slice("user-".length)),
        at: row.at,
        text: String(row.text ?? "").slice(0, 240),
        ...(row.promptId ? { promptId: row.promptId } : {}),
        ...(row.steer !== undefined ? { steer: true as const } : {}),
        ...(sentByPerson(row) ? {} : { others: true as const }),
      };
      prompts.push(open);
    }
    return prompts;
  }

  /// A reader scrolled far up holds a window: past `HELD_RECORDS + HELD_KEPT`, the newest go from the first
  /// turn start `HELD_KEPT` below the view (and `HELD_RECORDS` from the top). They return via `loadNewer`
  /// (afterSeq) or `returnToLatest`; live records only move live state (`heardAway`). Before, a 4 GB chat held
  /// every page passed. O(what leaves), once per `HELD_KEPT` records.
  private shedNewerHeld(): void {
    if (this.following || this.events.length <= HELD_RECORDS + HELD_KEPT) return;
    if (this.replayThrough !== undefined || this.snapshotHold || this.loadingNewer) return;
    if (this.indexedPlaceholders?.size || this.indexedGaps.length > 0) return;
    if ((this.events[0]?.seq ?? 1) < 1) return;
    if (!this.selectedSessionId || this.chatRows.holds(this.selectedSessionId)) return;
    const view = this.readerHeldRange();
    if (!view) return;
    const cut = newerCut(this.events, Math.max(HELD_RECORDS, view.last + HELD_KEPT), (seq) => this.spanningAt(seq));
    if (cut < 0 || this.events.length - cut < HELD_KEPT) return;
    const after = this.events[cut - 1]!.seq;
    const heard = this.lastSeqHeard;
    const left = this.newerLeft;
    const prompts = this.promptsHeldIn(this.events[cut]!.seq, Infinity);
    this.dropHeldRun(cut, this.events.length);
    this.lastSeq = after;
    if (left) {
      left.after = after;
      left.fold = undefined;
      left.prompts = dedupPromptHeadsByPromptId([...prompts, ...left.prompts.filter((head) => head.seq > after)]);
    } else this.newerLeft = { after, live: heard, prompts };
    this.emit("history");
  }

  /// Newest seq heard, including left newer records.
  private get lastSeqHeard(): number {
    return Math.max(this.lastSeq, this.newerLeft?.live ?? 0);
  }

  /// Live record while newer are left: updates live state and rail prompts, draws no row; `loadNewer` brings it.
  private heardAway(event: EventRecord): void {
    const left = this.newerLeft!;
    if (event.seq <= left.live) return;
    left.live = event.seq;
    this.sawPrompt(event);
    if (event.dir === "mux") {
      this.reduceLiveState(event);
      if (startsTurn(event) || event.kind === "turn_started") {
        if (!this.turnOpen) {
          this.turnStartedAtMs = event.at;
          this.turnModelHeardAtMs = undefined;
        }
        this.turnOpen = true;
      } else if (
        event.kind === "turn_heard" ||
        (event.kind === "turn_alive" && event.msg?.progress === "modelAnswered")
      ) {
        if (this.turnOpen) this.turnModelHeardAtMs = Math.max(this.turnModelHeardAtMs ?? 0, event.at);
      } else if (event.kind === "turn_end" || event.kind === "turn_result" || event.kind === "turn_error") {
        this.turnOpen = false;
        this.turnStartedAtMs = undefined;
        this.turnModelHeardAtMs = undefined;
        this.turnPromptAtMs = undefined;
        this.turnPrompt = undefined;
        this.turnCompacts = false;
        this.turnTokens = undefined;
        this.turnTokenSplit = undefined;
        this.runningTurnId = undefined;
      }
    }
    if (event.dir === "mux" && event.kind === "steer_withdrawn") {
      const pid = typeof event.msg?.promptId === "string" ? event.msg.promptId : "";
      if (pid) {
        if (!this.withdrawnSteerIds.has(pid)) {
          this.withdrawnSteerIds.add(pid);
          this.withdrawnSteerVersion += 1;
        }
        left.prompts = left.prompts.filter((head) => !(head.steer && head.promptId === pid));
      }
    } else if (startsTurn(event) || isPersonSteerEvent(event, { raw: true, context: this.incomingContext() })) {
      const promptId = typeof event.msg?.promptId === "string" ? event.msg.promptId : undefined;
      const head: InternalPromptHead = {
        seq: event.seq,
        at: event.at,
        text: String(event.msg?.text ?? "").slice(0, 240),
        ...(promptId ? { promptId } : {}),
        ...(event.msg?.steer === true ? { steer: true as const } : {}),
      };
      if (promptId && left.prompts.some((prior) => prior.promptId === promptId))
        left.prompts = [...left.prompts.filter((prior) => prior.promptId !== promptId), head];
      else left.prompts.push(head);
    }
    this.emitInFrame(event.kind, false);
  }

  /// Reads one page after the held records (afterSeq) when the transcript nears their end with `newerLeft`;
  /// folds on keeping live state, sheds the top (`shedWindowTop`). The last page makes the chat live again.
  loadNewer(): Promise<void> {
    if (this.loadingNewer) return this.loadingNewer;
    const left = this.newerLeft;
    const sessionId = this.selectedSessionId;
    if (!left || !sessionId || !this.canPageOlder()) return Promise.resolve();
    const generation = this.selectionGeneration;
    const epoch = this.historyEpoch;
    const after = left.after;
    const stale = () =>
      this.closed ||
      this.newerLeft !== left ||
      left.after !== after ||
      generation !== this.selectionGeneration ||
      this.selectedSessionId !== sessionId ||
      epoch !== this.historyEpoch;
    const loading = this.typed("_acpmux/events", {
      sessionId,
      afterSeq: after,
      limit: OLDER_PAGE_RECORDS,
      maxBytes: OLDER_PAGE_BYTES,
      kinds: ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])],
    })
      .then((result: any) => {
        if (stale()) return;
        const page = records(result?.events)
          .filter((event) => event.seq > after)
          .sort((a, b) => a.seq - b.seq);
        this.landNewer(page, result?.hasMore !== true);
      })
      .finally(() => {
        if (this.loadingNewer === loading) this.loadingNewer = undefined;
      });
    this.loadingNewer = loading;
    return loading;
  }

  /// Folds a `loadNewer` page from `newerLeft.fold`, then restores live fields. `whole`: page reaches the end,
  /// so its turn state is live and nothing is left.
  private landNewer(page: readonly EventRecord[], whole: boolean): void {
    const left = this.newerLeft!;
    const live = this.foldFields(FOLD_TURN_KEYS);
    const kept = this.foldFields(FOLD_LIVE_KEYS);
    Object.assign(this, left.fold ?? this.betweenTurns(), {
      optimisticPromptRows: new Map(),
      promptRowKeys: new Map(),
      optimisticPromptTexts: new Map(),
      promptAccepts: new Map(),
      waitingPermissions: new Map(),
    });
    for (const event of page) {
      if (event.seq <= (this.events.at(-1)?.seq ?? 0)) continue;
      this.events.push(event);
      this.lastSeq = event.seq;
      this.reduce(event);
    }
    this.sawPrompts(page);
    if (whole) {
      Object.assign(this, kept);
      const heard = left.live;
      this.newerLeft = undefined;
      this.shedPrompts = PromptHeads.EMPTY;
      this.shedSteerByPromptId.clear();
      this.shedPromptsVersion += 1;
      const sessionId = this.selectedSessionId;
      // Records the page missed (other kinds, or written mid-read): read as a gap.
      if (sessionId && heard > this.lastSeq)
        this.readMissedAfterLag(sessionId, this.selectionGeneration, this.lastSeq, 0);
    } else {
      left.fold = this.foldFields(FOLD_TURN_KEYS);
      left.after = this.lastSeq;
      Object.assign(this, live, kept);
      left.prompts = left.prompts.filter((head) => head.seq > left.after);
    }
    this.shedWindowTop();
    this.emit("history");
  }

  /// Scrolling down a window sheds its oldest past the bound, at a turn start `HELD_KEPT` above the view
  /// (as `shedOlderHeld`).
  private shedWindowTop(): void {
    if (!this.newerLeft || this.events.length <= HELD_RECORDS + HELD_KEPT) return;
    if (this.replayThrough !== undefined || this.loadingOlder || this.snapshotHold) return;
    if ((this.events[0]?.seq ?? 1) < 1) return;
    const view = this.readerHeldRange();
    if (!view) return;
    const limit = Math.min(this.events.length - HELD_RECORDS, view.first - HELD_KEPT);
    if (limit <= 0) return;
    let cut = rebuildCut(this.events, Infinity, Infinity, this.events.length - limit);
    cut = spanCut(this.events, cut, (seq) => this.spanningAt(seq));
    if (cut <= 0) return;
    this.shedHeld(this.promptsHeldIn(-Infinity, this.events[cut]!.seq));
    this.dropHeldRun(0, cut);
    this.turnOpener = undefined;
    this.historyExhausted = false;
    this.historyEpoch += 1;
    this.cancelOlderPaging();
  }

  /// The record row `id` of the shown chat was made by: a kept place carries it, so a reopen reads the
  /// page around it (`loadThrough`) instead of drawing the newest page and paging up to it.
  rowSeq(id: string): number | undefined {
    return this.rows.madeAt(id);
  }

  /// Transcript's end is not the chat's.
  hasNewerLeft(): boolean {
    return this.newerLeft !== undefined;
  }

  /// To latest (Jump, send, End) with `newerLeft`: one read of the newest page, as an open; one
  /// meeting the held records folds onto them.
  returnToLatest(): Promise<void> {
    const left = this.newerLeft;
    const sessionId = this.selectedSessionId;
    if (!left || !sessionId) return Promise.resolve();
    if (this.loadingNewer) return this.loadingNewer.then(() => this.returnToLatest());
    const generation = this.selectionGeneration;
    const stale = () =>
      this.closed ||
      this.newerLeft !== left ||
      generation !== this.selectionGeneration ||
      this.selectedSessionId !== sessionId;
    const loading = (async () => {
      const result: any = await this.typed("_acpmux/events", {
        sessionId,
        beforeSeq: Math.max(left.live, left.after) + 1,
        limit: OLDER_PAGE_RECORDS,
        maxBytes: OLDER_PAGE_BYTES,
        kinds: ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])],
      });
      if (stale()) return;
      const page = records(result?.events).sort((a, b) => a.seq - b.seq);
      if (page.length === 0 || page[0]!.seq <= left.after + 1) {
        this.landNewer(
          page.filter((event) => event.seq > left.after),
          true,
        );
        return;
      }
      // From first turn start, else keep opener.
      const start = startsTurn(page[0]!) ? 0 : newerCut(page, 0, () => Infinity);
      const held = page.slice(Math.max(0, start));
      const opener = start < 0 ? await this.fetchTurnOpener(sessionId, held, true) : undefined;
      if (stale()) return;
      const heard = left.live;
      this.newerLeft = undefined;
      this.shedPrompts = PromptHeads.EMPTY;
      this.shedSteerByPromptId.clear();
      this.shedPromptsVersion += 1;
      this.events = held;
      this.turnOpener = opener;
      this.historyExhausted = false;
      this.historyEpoch += 1;
      this.olderCarry = undefined;
      this.cancelOlderPaging();
      this.rebuildKeepingLiveState();
      this.emit("history");
      if (heard > this.lastSeq) this.readMissedAfterLag(sessionId, generation, this.lastSeq, 0);
    })().finally(() => {
      if (this.loadingNewer === loading) this.loadingNewer = undefined;
    });
    this.loadingNewer = loading;
    return loading;
  }

  /// Rail jump past the window (`laterPrompts`): the prompt's page plus the prior page's whole turns, one
  /// round trip, become the window; true once held. Without the prior page an older read refolded first
  /// (254-338 ms, bench/chat-fast-scroll.bench.ts rail_click_paint p95).
  private async jumpNewer(seq: number): Promise<boolean> {
    const left = this.newerLeft;
    const sessionId = this.selectedSessionId;
    if (!left || !sessionId) return false;
    if (this.loadingNewer) await this.loadingNewer.catch(() => undefined);
    if (this.newerLeft !== left || seq <= left.after) return this.loadThrough(seq);
    const generation = this.selectionGeneration;
    const kinds = ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])];
    // A failed prior page only costs room above.
    const before = this.typed("_acpmux/events", {
      sessionId,
      beforeSeq: seq,
      limit: OLDER_REST_PAGE_RECORDS,
      maxBytes: OLDER_REST_PAGE_BYTES,
      kinds,
    }).catch(() => undefined);
    let result: any;
    try {
      result = await this.typed("_acpmux/events", {
        sessionId,
        afterSeq: seq - 1,
        limit: OLDER_REST_PAGE_RECORDS,
        maxBytes: OLDER_REST_PAGE_BYTES,
        kinds,
      });
    } catch {
      return false;
    }
    const prior = await before;
    if (this.closed || this.newerLeft !== left || generation !== this.selectionGeneration) return false;
    const page = records(result?.events)
      .filter((event) => event.seq >= seq)
      .sort((a, b) => a.seq - b.seq);
    if (page[0]?.seq !== seq) return false;
    // Prior page from its first whole turn.
    const older = records(prior?.events)
      .filter((event) => event.seq > 0 && event.seq < seq)
      .sort((a, b) => a.seq - b.seq);
    const start = older.length === 0 ? -1 : startsTurn(older[0]!) ? 0 : newerCut(older, 0, () => Infinity);
    const above = start >= 0 ? older.slice(start) : [];
    // The window's prompts stay on the rail as earlier ones.
    this.shedHeld(this.promptsHeldIn(-Infinity, Infinity));
    const whole = result?.hasMore !== true;
    left.prompts = left.prompts.filter((head) => head.seq > page.at(-1)!.seq);
    if (whole) this.newerLeft = undefined;
    else {
      left.after = page.at(-1)!.seq;
      left.fold = undefined;
    }
    this.events = above.length > 0 ? [...above, ...page] : page;
    this.turnOpener = undefined;
    this.historyExhausted = false;
    this.historyEpoch += 1;
    this.olderCarry = undefined;
    this.cancelOlderPaging();
    this.clearIndexedHistory();
    this.windowReplaced = true;
    this.rebuildKeepingLiveState();
    this.emit("history");
    if (whole && left.live > this.lastSeq) this.readMissedAfterLag(sessionId, generation, this.lastSeq, 0);
    return true;
  }

  /// Holds the record `seq` a reopened chat's kept place was made by, before the chat draws
  /// (TanStackTranscript `openAround`): far above the held records, the pages either side of it
  /// become the window (`jumpAround`), one round trip each way at once; near, the older pages come in
  /// as a rail jump's do (`loadThrough`). True once held.
  async openAround(seq: number): Promise<boolean> {
    const generation = this.selectionGeneration;
    if (this.firstSeq !== undefined && this.firstSeq <= seq) return true;
    if (await this.jumpAround(seq))
      return generation === this.selectionGeneration && this.firstSeq !== undefined && this.firstSeq <= seq;
    return generation === this.selectionGeneration && this.loadThrough(seq);
  }

  /// A place far above the held records (a reopened chat's kept place):
  /// the page from `seq` on and the page before it, read in parallel, become the window from the first
  /// whole turn above `seq`, newer left (`newerLeft`), so `loadNewer`/`returnToLatest` bring the rest.
  /// False when near (the walk is a page or two), unwindowable, or the read missed `seq`.
  private async jumpAround(seq: number): Promise<boolean> {
    const sessionId = this.selectedSessionId;
    const first = this.firstSeq;
    if (!sessionId || first === undefined || first - seq <= HELD_RECORDS) return false;
    if (this.replayThrough !== undefined || this.chatRows.holds(sessionId) || (this.events[0]?.seq ?? 1) < 1)
      return false;
    const generation = this.selectionGeneration;
    const kinds = ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])];
    // A failed prior page only costs room above.
    const before = this.typed("_acpmux/events", {
      sessionId,
      beforeSeq: seq,
      limit: OLDER_REST_PAGE_RECORDS,
      maxBytes: OLDER_REST_PAGE_BYTES,
      kinds,
    }).catch(() => undefined);
    let result: any;
    try {
      result = await this.typed("_acpmux/events", {
        sessionId,
        afterSeq: seq - 1,
        limit: OLDER_REST_PAGE_RECORDS,
        maxBytes: OLDER_REST_PAGE_BYTES,
        kinds,
      });
    } catch {
      return false;
    }
    const prior = await before;
    if (this.closed || generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return false;
    // Only what lies before the held records: a page reaching them is near, and the walk folds onto them.
    const held = this.firstSeq ?? first;
    const page = [...records(prior?.events), ...records(result?.events)]
      .filter((event) => event.seq > 0 && event.seq < held)
      .sort((a, b) => a.seq - b.seq);
    // The row's own record, else the first one after it the read kept (a kind it leaves out).
    const target = page.find((event) => event.seq >= seq)?.seq;
    return target !== undefined && this.jumpWindow(page, target, true);
  }

  /// Rail jump over a window above (`loadThrough`): the prompt's page becomes the window, newer left
  /// (`newerLeft`). False if near, or unwindowable (replay, native history, store): merge instead.
  /// `above`: keep the page's whole turns above the target's too (a reopened place, `jumpAround`), so the
  /// rows over the reader's are there on the first frame instead of paging in under it.
  private jumpWindow(page: readonly EventRecord[], seq: number, above = false): boolean {
    const first = this.firstSeq;
    const sessionId = this.selectedSessionId;
    if (first === undefined || !sessionId || first - seq <= HELD_RECORDS) return false;
    if (this.replayThrough !== undefined || this.chatRows.holds(sessionId) || (this.events[0]?.seq ?? 1) < 1)
      return false;
    const sorted = [...page].sort((a, b) => a.seq - b.seq);
    const targetIdx = sorted.findIndex((event) => event.seq === seq);
    if (targetIdx < 0) return false;
    let startIdx = above ? sorted.findIndex((event, at) => at <= targetIdx && startsTurn(event)) : targetIdx;
    if (above) {
      if (startIdx < 0) return false;
    } else if (!startsTurn(sorted[targetIdx]!)) {
      startIdx = -1;
      for (let i = targetIdx - 1; i >= 0; i -= 1) {
        if (startsTurn(sorted[i]!)) {
          startIdx = i;
          break;
        }
      }
      if (startIdx < 0) return false;
    }
    const held = sorted.slice(startIdx);
    // End at the last turn start after `seq` so reads forward fold between turns. Keep all whole turns: the target's
    // alone looked like following, so `returnToLatest` jumped away (bench/thread-rail-jump.bench.ts).
    const minCut = targetIdx - startIdx + 1;
    let end = -1;
    for (let at = newerCut(held, minCut, () => Infinity); at > 0; at = newerCut(held, at + 1, () => Infinity)) end = at;
    const window = end > 0 ? held.slice(0, end) : held;
    const after = window.at(-1)!.seq;
    if (after >= first) return false;
    const heard = this.lastSeqHeard;
    const prompts = dedupPromptHeadsByPromptId(
      [...this.promptsHeldIn(-Infinity, Infinity), ...(this.newerLeft?.prompts ?? [])].filter(
        (head) => head.seq > after,
      ),
    );
    this.newerLeft = { after, live: heard, prompts };
    this.shedPrompts = PromptHeads.EMPTY;
    this.shedSteerByPromptId.clear();
    this.shedPromptsVersion += 1;
    this.events = window;
    this.turnOpener = undefined;
    this.historyExhausted = false;
    this.historyEpoch += 1;
    this.olderCarry = undefined;
    this.cancelOlderPaging();
    this.clearIndexedHistory();
    this.windowReplaced = true;
    this.rebuildKeepingLiveState();
    this.emit("history");
    return true;
  }

  /// Prompts newer than the held records while `newerLeft` (shed, new, or `promptIndex`), oldest first;
  /// rail ticks after held ones.
  private laterShown?: {
    left: object;
    after: number;
    prompts: readonly InternalPromptHead[];
    count: number;
    index?: PromptHeads;
    held: number;
    withdrawn: number;
    list: PromptHeads;
  };
  private shownLaterPrompts(): PromptHeads {
    const left = this.newerLeft;
    if (!left) return NO_EARLIER_PROMPTS;
    const indexEntry = this.promptIndex;
    const index = indexEntry?.heads;
    const heldVersion = this.rows.heldSteerPromptIdsVersion;
    const withdrawnVersion = this.withdrawnSteerVersion;
    const kept = this.laterShown;
    if (
      kept &&
      kept.left === left &&
      kept.after === left.after &&
      kept.prompts === left.prompts &&
      kept.count === left.prompts.length &&
      kept.index === index &&
      kept.held === heldVersion &&
      kept.withdrawn === withdrawnVersion
    )
      return kept.list;
    const from = left.after + 1;
    let base = index ?? PromptHeads.EMPTY;
    if (indexEntry?.steerByPromptId?.size && left.prompts.length > 0) {
      const leftByPid = new Map<string, number>();
      for (const head of left.prompts) if (head.promptId && head.seq >= from) leftByPid.set(head.promptId, head.seq);
      const omitSeqs = new Set<number>();
      for (const [pid, seq] of indexEntry.steerByPromptId) {
        if (seq < from) continue;
        const newerSeq = leftByPid.get(pid);
        if (newerSeq !== undefined && newerSeq !== seq) omitSeqs.add(seq);
      }
      if (omitSeqs.size > 0) base = omitPromptSeqs(base, omitSeqs);
    }
    const extraSteers = new Set<string>();
    for (const head of left.prompts) if (head.steer && head.promptId) extraSteers.add(head.promptId);
    let list = mergeWithoutDuplicateSteers(base, left.prompts, extraSteers, from, Infinity);
    const heldSteers = this.rows.heldSteerPromptIds();
    if (heldSteers.size > 0 || this.withdrawnSteerIds.size > 0) {
      const omitIds = new Set<string>(this.withdrawnSteerIds);
      for (const pid of heldSteers.keys()) omitIds.add(pid);
      list = omitPromptIds(list, omitIds);
    }
    this.laterShown = {
      left,
      after: left.after,
      prompts: left.prompts,
      count: left.prompts.length,
      index,
      held: heldVersion,
      withdrawn: withdrawnVersion,
      list,
    };
    return list;
  }

  /// A turn that ended live is redrawn from stored records: under load acpmux drops slow clients' chunks
  /// and markers get lost, leaving holes ("without a focus-ring-stuck-2") (Leo, 2026-11-06: "your sends
  /// are getting busted intermittently as things load"). One O(turn) read; missing records are merged.
  /// Retries on `LAG_RETRY_MS` until chat change or pane close.
  private checkFinishedTurn(sessionId: string, endSeq: number, attempt = 0): void {
    const generation = this.selectionGeneration;
    // A turn read before the journal went back may hold the records it lost (`rewindEpoch`).
    const epoch = this.rewindEpoch;
    // Scan back to the prior turn's `turn_result` (this turn's `turn_end`/`turn_error` precede its own result)
    // and read after it, not from the first held prompt: a lost or stale-dropped prompt was never re-read
    // (test/transcript-delivery-property.test.ts). Older turns read from the oldest held.
    let afterSeq: number | undefined;
    for (let index = this.events.length - 1; index >= 0; index--) {
      const event = this.events[index]!;
      if (event.seq >= endSeq) continue;
      if (event.dir === "mux" && event.kind === "turn_result") {
        afterSeq = event.seq;
        break;
      }
    }
    if (afterSeq === undefined) {
      const oldest = this.events[0]?.seq;
      if (oldest === undefined || oldest >= endSeq) return;
      afterSeq = oldest - 1;
    }
    if (afterSeq + 1 >= endSeq) return;
    this.repairTurns({ sessionId, generation, epoch, afterSeq, endSeq, attempt });
  }

  /// One repair read per page at a time; turn ends and retries meanwhile widen the next range, so a burst
  /// costs two reads. A 100k-row chat (chat-100k-flat bench, 2026-11-15) queued 41,664 reads at 16x idle
  /// CPU. Paged, O(records since last read).
  private repairTurns(range: TurnRepair): void {
    if (this.turnRepairOut) {
      const next = this.turnRepairNext;
      this.turnRepairNext =
        next && next.sessionId === range.sessionId && next.generation === range.generation
          ? {
              ...range,
              afterSeq: Math.min(next.afterSeq, range.afterSeq),
              endSeq: Math.max(next.endSeq, range.endSeq),
              attempt: Math.min(next.attempt, range.attempt),
              epoch: Math.max(next.epoch, range.epoch),
            }
          : range;
      return;
    }
    const { sessionId, generation, epoch, afterSeq, endSeq, attempt } = range;
    // A turn read before the journal went back may hold the records it lost (`rewindEpoch`).
    const current = () => this.readCurrent(sessionId, generation, epoch);
    this.turnRepairOut = true;
    void this.readTurnRecords(sessionId, generation, afterSeq, endSeq)
      .then(
        (stored) => {
          if (!current()) return;
          // Compare only the range: O(range).
          const held = new Set<number>();
          for (let at = firstHeldFrom(this.events, afterSeq + 1); at < this.events.length; at += 1) {
            const seq = this.events[at]!.seq;
            if (seq > endSeq) break;
            held.add(seq);
          }
          const missing = stored.filter((event) => !held.has(event.seq));
          if (missing.length === 0) return;
          let from = Infinity;
          for (const event of missing) from = Math.min(from, event.seq);
          mergeIntoHeld(this.events, missing);
          this.sawPrompts(missing);
          this.rebuildKeepingLiveState(from - 1);
          this.emit("connected");
        },
        () => {
          const delay = LAG_RETRY_MS[attempt];
          if (delay === undefined) return;
          setTimeout(() => {
            if (current()) this.repairTurns({ ...range, attempt: attempt + 1 });
          }, delay);
        },
      )
      .finally(() => {
        this.turnRepairOut = false;
        const next = this.turnRepairNext;
        this.turnRepairNext = undefined;
        if (
          next &&
          !this.closed &&
          next.generation === this.selectionGeneration &&
          this.selectedSessionId === next.sessionId
        )
          this.repairTurns(next);
      });
  }

  /// Records (afterSeq, endSeq], paged.
  private async readTurnRecords(
    sessionId: string,
    generation: number,
    afterSeq: number,
    endSeq: number,
  ): Promise<EventRecord[]> {
    const stored: EventRecord[] = [];
    for (let cursor = afterSeq; cursor < endSeq;) {
      const result = await this.typed("_acpmux/events", {
        sessionId,
        afterSeq: cursor,
        limit: 5_000,
        kinds: ["transcript"],
      });
      if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return [];
      const page = records(result?.events);
      stored.push(...page.filter((event) => event.seq <= endSeq));
      if (result?.hasMore !== true) break;
      const next = page.length === 0 ? cursor : Math.max(...page.map((event) => event.seq));
      // hasMore with nothing past the cursor would loop: fail, so `repairTurns` retries on bounded delays.
      if (next <= cursor) {
        this.wire.lifecycle("turn repair read stalled", { sessionId, afterSeq: cursor, newestSeq: next });
        // l10n-allow: internal, never shown.
        throw new StalledReadError(`turn repair read: a page after ${cursor} said more but held nothing past it`);
      }
      cursor = next;
    }
    return stored;
  }

  private noticeRefusal(event: EventRecord, durable = false): void {
    if (event.kind !== "prompt_refused") return;
    const msg = event.msg ?? {};
    const promptId = msg.promptId;
    const recovery = msg.errorCode === "correction_incomplete" || msg.errorCode === "correction_unconfirmed";
    if (typeof promptId !== "string" || !promptId || recovery !== durable) return;
    if (durable) {
      // Held senders get a Retry bubble. An echoed steer can be refused while offline.
      const delivery = this.deliveries.get(promptId);
      const row = delivery && this.rows.get(delivery.rowId);
      if (row && (row.failed || this.steersOnStart.has(promptId))) return;
      [this.waitingSteers, this.lateSteers] = retireRefusedSteer(
        promptId,
        this.rows,
        this.steerRows,
        this.promptRowKeys,
        this.waitingSteers,
        this.lateSteers,
      );
    } else if (this.sentPrompts.has(promptId)) return;
    const id = durable ? `refusal-${event.seq}` : noticeId("notice-refused");
    this.rows.set(id, { id, version: 1, at: event.at, kind: "notice", text: refusalMessage(msg, true) });
  }

  /// Snapshots once per display frame.
  private emitInFrame(connection: string, streamGrew = false): void {
    if (this.scrollStorm.holdIfScrolling(this.following, connection, streamGrew)) return;
    const schedule = AcpmuxDirectClient.scheduleFrame;
    if (!schedule) return this.emit(connection);
    const scheduled = this.frameSnapshot !== undefined;
    this.frameSnapshot = connection;
    // Hidden pages publish on visibility's first frame; no 50 ms timer or frame wakes the renderer.
    // Never swallow the initial cold-open/adoption snapshot for a newly selected chat.
    if (!pageShown()) {
      if (this.coldOpenMustDraw(connection)) {
        this.frameSnapshot = undefined;
        this.emit(connection);
        return;
      }
      this.observeWorking();
      this.hiddenEmit = connection;
      this.frameSnapshot = undefined;
      if (this.hiddenDraw !== undefined) {
        clearTimeout(this.hiddenDraw);
        this.hiddenDraw = undefined;
      }
      return;
    }
    // Visible pages wait for the next frame (hidden ones returned above).
    if (!pageShown() && this.workingNow() !== this.drawnWorking) return this.emit(connection);
    if (!pageShown() && !streamGrew) {
      this.hiddenDraw ??= setTimeout(() => {
        this.hiddenDraw = undefined;
        const pending = this.frameSnapshot;
        if (pending !== undefined && !this.closed) this.emit(pending);
      }, HIDDEN_DRAW_MS);
      return;
    }
    // A frame already asked for, even if emptied by a hidden snapshot: no second.
    if (scheduled || this.frameRequest) return;
    const request: { cancel?: () => void } = {};
    this.frameRequest = request;
    request.cancel =
      schedule(() => {
        if (this.frameRequest === request) this.frameRequest = undefined;
        const pending = this.frameSnapshot;
        if (pending !== undefined && !this.closed) this.drawFrame(() => this.emit(pending));
      }) ?? undefined;
  }

  /// Drawn tail's open turn awaits acpmux run status: same selection generation, no attach answer, no idle listing.
  private tailMidTurnShown(): boolean {
    const mid = this.tailMidTurn;
    if (!mid || mid.sessionId !== this.selectedSessionId || mid.generation !== this.selectionGeneration) return false;
    if (this.attachedGeneration === this.selectionGeneration) return false;
    // Listed non-running ends the guess; running waits on the turn's state (rows never flip).
    const listed = this.sessions.find((session) => session.sessionId === mid.sessionId);
    return listed === undefined || listed.status === "running";
  }

  /// Drawn tail's open turn was awaiting list status (`tailMidTurn`) and the list now says the chat
  /// is no longer running: end the kept turn provisionally so its tool calls stay folded until attach
  /// brings the real `turn_result`.
  private settleTailMidTurn(): void {
    const mid = this.tailMidTurn;
    if (!mid || mid.sessionId !== this.selectedSessionId || mid.generation !== this.selectionGeneration) return;
    if (this.attachedGeneration === this.selectionGeneration) {
      this.tailMidTurn = undefined;
      return;
    }
    const listed = this.sessions.find((session) => session.sessionId === mid.sessionId);
    if (listed === undefined || listed.status === "running") return;
    this.tailMidTurn = undefined;
    if (keptTurnFinished(listed) && !this.keptTurnEnd) this.endKeptTurn(this.runningTurnId);
  }

  /// Whether the open turn is a `/compact` (with or without instructions): it ends with its compaction.
  private compactTurnRunning(): boolean {
    return this.turnOpen && this.turnCompacts;
  }

  /// The snapshot's `isWorking`.
  private workingNow(summary = this.summary): boolean {
    return (
      this.replayThrough === undefined &&
      // Paused queue may list as running.
      (this.turnOpen || this.summaryRuns(summary))
    );
  }

  /// This chat's and listed chats' names, telling `sender -> receiver: …` from the person's
  /// (conversation/incomingMessage.ts). Unlisted senders are kept so a later list rereads rows.
  private incomingContext(): IncomingContext {
    return {
      isThisChat: (name) => {
        const listed = this.sessions.find((session) => session.sessionId === this.selectedSessionId);
        const lower = name.toLowerCase();
        return [this.summary, listed].some((chat) =>
          [chat?.name, chat?.shortName].some((own) => typeof own === "string" && own.trim().toLowerCase() === lower),
        );
      },
      isChat: (name) => {
        const known = this.sessions.some((session) => namesChat(session, name));
        if (!known) this.unknownSenders.add(name);
        return known;
      },
    };
  }

  /// New listed chats: an addressed prompt naming a then-unknown sender rereads the rows to draw as
  /// its message, as does a queued prompt whose `queued` record still holds its text (not edited).
  /// True when it rebuilt the chat's rows.
  private recheckSenders(added: readonly Session[]): boolean {
    if (this.unknownSenders.size === 0 || !this.selectedSessionId || this.events.length === 0) return false;
    if (![...this.unknownSenders].some((name) => added.some((session) => namesChat(session, name)))) return false;
    this.rebuildKeepingLiveState();
    const queued = new Map<string, any>();
    for (const event of [...this.events].sort((a, b) => a.seq - b.seq)) {
      const id = event.msg?.promptId ? String(event.msg.promptId) : "";
      if (event.kind === "queued" && id) queued.set(id, event.msg);
      else if (event.kind === "queue_updated" && id) queued.delete(id);
    }
    this.queue = this.queue.map((entry) => {
      const msg = queued.get(entry.id);
      if (entry.message || entry.inbox || !msg || String(msg.text ?? "") !== entry.prompt) return entry;
      const message = queuedMessage(msg, this.incomingContext());
      return message
        ? keepStopHold(
            queuedEntry(
              entry.id,
              entry.prompt,
              entry.next === true,
              entry.sending === true,
              entry.images,
              message,
              entry.author,
              entry.inlineParts,
              undefined,
              entry,
            ),
            entry,
          )
        : entry;
    });
    return true;
  }

  /// The chat's own thread, never a subagent's (subagentFold.ts ``isChat``).
  private chatThread(): string | undefined {
    const listed = this.sessions.find((session) => session.sessionId === this.selectedSessionId);
    const thread = this.summary?.agentSessionId ?? listed?.agentSessionId;
    return typeof thread === "string" && thread ? thread : undefined;
  }

  /// Thread learned after folding: records an older acpmux tagged as its own subagent, parent or
  /// owner (a Codex child's parent) refold by lineage so its rows stop nesting.
  private learnChatThread(): void {
    const thread = this.chatThread();
    if (thread) {
      this.subagents.setRoot(thread);
      this.takeSubagentRows();
    }
    // Redraw pre-harness shell agents (subagentFold.ts ``deferredRun``).
    if (this.summary?.harness && !this.subagents.harness && this.subagents.deferredRun) {
      this.rebuildKeepingLiveState();
      return;
    }
    if (!thread || this.subagents.chat === thread || !this.subagents.names(thread)) return;
    this.rebuildKeepingLiveState();
  }

  /// With `changedFrom` (oldest changed), a transcript refolds only its newest
  /// `REBUILD_WINDOW` records, cut back to their turn's start and `changedFrom`; rows above stay.
  /// Full refolds per repair cost CPU and memory (Leo, 2026-11-09, 1.37M events, 125% CPU: "im not
  /// properly seeing your messages"; 2026-11-12: "even if a chat is long, there should be no
  /// percievable difference"). A seek (`replayThrough`) folds all. `newest`: records a refold may
  /// fold before cutting back (`rebuildCut`).
  private rebuild(changedFrom?: number, newest?: number): void {
    const left = this.newerLeft;
    if (!left) return this.rebuildHeld(changedFrom, newest);
    // Held window ends early (`newerLeft`): keep live turn state, not the refold's.
    const live = this.foldFields(FOLD_TURN_KEYS);
    this.rebuildHeld(changedFrom, newest);
    left.fold = this.foldFields(FOLD_TURN_KEYS);
    Object.assign(this, live);
  }

  /// Set by a window-replacing rail jump: keep no frames.
  private windowReplaced = false;
  private rebuildHeld(changedFrom?: number, newest?: number): void {
    const through = this.replayThrough ?? Number.POSITIVE_INFINITY;
    // A running subagent's turn must refold too.
    let openSince = Infinity;
    for (const agent of this.subagents.all())
      if (agent.state === "running") openSince = Math.min(openSince, agent.startedAt);
    let cut =
      this.replayThrough === undefined && changedFrom !== undefined
        ? rebuildCut(this.events, changedFrom, openSince, newest)
        : 0;
    // Nothing held past `changedFrom`: fold all.
    if (cut >= this.events.length) cut = 0;
    // Rows/subagents spanning the cut (compaction, call update, ongoing subagent) would draw twice
    // or lose their top: move the cut back until none spans. Each step reads only what it passed.
    const named = new Set<string>();
    let read = this.events.length;
    if (cut > 0)
      for (const agent of this.subagents.all())
        if (agent.state === "running" || (agent.endedAt ?? -Infinity) >= this.events[cut]!.at) named.add(agent.id);
    // ends: `cut` falls each pass or breaks
    while (cut > 0) {
      const { seq } = this.events[cut]!;
      for (; read > cut; read -= 1) {
        const event = this.events[read - 1]!;
        SubagentFold.namedIn(event, sessionUpdate(event), this.selectedSessionId, (id) => named.add(id));
      }
      let from = this.rows.spanningFrom(seq);
      for (const id of named) {
        const first = this.subagentFirstSeen.get(id);
        if (first !== undefined && first < seq) from = Math.min(from, first);
      }
      if (from === Infinity) break;
      const next = rebuildCut(this.events, Math.min(changedFrom!, from), openSince);
      if (next >= cut) break;
      cut = next;
    }
    // Pages hold every streamed update; replays keep them for seeking. Past a cut only refolded
    // records thin, in place: O(window).
    let events: EventRecord[];
    if (cut > 0) {
      events = this.events.slice(cut);
      const thinned = thinStreamedOutputs(events);
      if (thinned !== events) {
        for (let index = 0; index < thinned.length; index += 1) this.events[cut + index] = thinned[index]!;
        events = thinned;
      }
    } else {
      // Seq-ordered copy; no sort (`heldBySeq`).
      if (this.replayThrough === undefined) this.events = thinStreamedOutputs(heldBySeq(this.events));
      events = heldBySeq(this.events, through);
    }
    // First seq of kept rows.
    const frozenBefore = cut > 0 ? events[0]!.seq : undefined;
    const from = Math.min(
      events[0]?.seq ?? Infinity,
      frozenBefore === undefined ? (this.turnOpener?.seq ?? Infinity) : Infinity,
    );
    // Keep the checkpoint only if before window and seek; else replay derives it.
    const retiredAt = this.retiredCompactionTurnId
      ? (this.retiredCompactionSeq ?? this.rows.get(`summary-${this.retiredCompactionTurnId}`)?.seq)
      : undefined;
    if (retiredAt === undefined || retiredAt >= from || retiredAt > through) {
      this.retiredCompactionTurnId = undefined;
      this.retiredCompactionSeq = undefined;
    }
    if (this.compactionFenceSeq !== undefined && (this.compactionFenceSeq >= from || this.compactionFenceSeq > through))
      this.compactionFenceSeq = undefined;
    // Rows shown before a reset; only refolded ones are compared (kept rows match).
    const previous = new Map(this.shownRowsToKeep() ?? []);
    for (const row of frozenBefore === undefined ? this.rows.values() : this.rows.rowsFrom(frozenBefore))
      previous.set(row.id, row);
    // Past a cut, senders above stay unknown (`recheckSenders` refolds).
    if (frozenBefore === undefined) this.unknownSenders.clear();
    // In-flight prompts keep optimistic rows until settled; failed ones stay as unsent. Keep only
    // those awaiting acceptance: all durable keys would show future rows on an earlier seek.
    const inFlight = new Set(this.optimisticPromptRows.values());
    // Those rows keep their place in the order.
    const keep = (row: AcpmuxRow) => row.failed === true || inFlight.has(row.id);
    // Past a cut, refold only below it. Drop any provisional kept-tail end first so a partial
    // rebuild never leaves it behind alongside the real `turn_result`.
    if (this.keptTurnEnd) this.rows.delete(this.keptTurnEnd.id);
    if (frozenBefore === undefined) {
      this.rows.retain(keep);
      this.rows.forgetChanges();
      this.subagentFirstSeen.clear();
      this.subagentLastSeen.clear();
    } else {
      this.rows.retainFrom(frozenBefore, keep);
      this.rows.forgetChangesFrom(frozenBefore);
    }
    // Refound from init lines, so seeks drop later ones; above a cut they stay.
    const above = (seq: number) => frozenBefore !== undefined && seq < frozenBefore;
    if (!above(this.latestRecap?.seq ?? Infinity)) {
      this.latestRecap = undefined;
      if (this.since?.recap) this.since = { ...this.since, recap: undefined };
    }
    this.runChanges = this.runChanges.filter((change) => above(change.seq));
    for (const id of this.runChangeRows)
      if (!this.runChanges.some((change) => `${SESSION_START_ROW}-${change.seq}` === id)) this.runChangeRows.delete(id);
    if (!above(this.latestStart?.seq ?? Infinity)) this.latestStart = undefined;
    const nativeSeed = above(this.nativeSeed?.seq ?? Infinity) ? this.nativeSeed : undefined;
    this.waitingSteers = [];
    this.interrupting = undefined;
    this.awaiting = undefined;
    // Past a cut, state from turns above (ended turns, compaction time, reactions, helper lines) and
    // id→row maps stay, so refolded records find rows above (a steer, a plan call); refold resets its own.
    if (frozenBefore === undefined) {
      this.endedTurns.clear();
      this.supersededTurns.clear();
      this.steerRows.clear();
      this.promptsShown.clear();
      this.sentFromPrompts.clear();
      this.inboxClaimRows.clear();
    }
    this.stoppingTurn = undefined;
    this.lateSteers = [];
    this.firstSeq = undefined;
    // Refound by `reduceEvent`.
    this.nativeSeed = nativeSeed;
    this.forgetSuggestion();
    this.lastSeq = 0;
    this.turnOpen = false;
    this.keptTurnEnd = undefined;
    this.turnEndSeen = false;
    this.turnStartedAtMs = undefined;
    this.turnModelHeardAtMs = undefined;
    this.turnPromptAtMs = undefined;
    this.runningTurnId = undefined;
    this.autoResumedAttempt = undefined;
    this.cacheCompactPrompt = false;
    this.turnPrompt = undefined;
    this.turnCompacts = false;
    this.turnTokens = undefined;
    this.turnTokenSplit = undefined;
    this.lastReplyRow = undefined;
    this.streamingAssistant = undefined;
    this.streamingAssistantMessageId = undefined;
    this.streamingSegment = undefined;
    this.assistantCut = false;
    this.personCut = false;
    this.pausedReply = undefined;
    this.lastNamedReply = undefined;
    // Only refolded rows retake chunks.
    if (frozenBefore === undefined) {
      this.replyChunkSeq.clear();
      this.replyChunks.clear();
      this.chunkSeqRow.clear();
      this.suppressedErrorChunkSeqs.clear();
    } else {
      for (const [row, seq] of this.replyChunkSeq) if (seq >= frozenBefore) this.replyChunkSeq.delete(row);
      for (const [row, chunks] of this.replyChunks) {
        const kept = chunks.filter((chunk) => chunk.seq < frozenBefore);
        for (const chunk of chunks) if (chunk.seq >= frozenBefore) this.chunkSeqRow.delete(chunk.seq);
        if (kept.length === 0) this.replyChunks.delete(row);
        else if (kept.length !== chunks.length) this.replyChunks.set(row, kept);
      }
      for (const seq of this.suppressedErrorChunkSeqs)
        if (seq >= frozenBefore) this.suppressedErrorChunkSeqs.delete(seq);
    }
    this.streamingActivity = undefined;
    if (frozenBefore === undefined) {
      this.supersededMessageIds.clear();
      this.supersededRowIds.clear();
      this.messageRows.clear();
      this.offerRows.clear();
      this.receivedOffers.clear();
      this.presetApprovals.clear();
      this.presetApprovalRemoved.clear();
      this.compactionHeardAt.clear();
      this.toolRows.clear();
      this.openCalls.clear();
      this.toolRowScopes.clear();
    } else {
      // Past a cut, rows above keep lookups (message, call, offer, preset approval); refold resets own.
      this.presetApprovals.forgetFrom(frozenBefore);
    }
    if (frozenBefore === undefined) {
      this.reactions.clear();
      this.reactionOrigins.clear();
      this.freshReactions.clear();
      this.backgroundSources.clear();
      this.sourceLines.clear();
    }
    if (frozenBefore === undefined) this.planCalls.clear();
    // The refold's prompt resets it.
    this.currentToolScope = undefined;
    // Past a cut, subagent views above stay (`publishedSubagentViews`) for group rows;
    // none still runs (`openSince`), refold views win.
    this.frozenSubagentViews =
      frozenBefore === undefined ? undefined : { ...this.frozenSubagentViews, ...this.subagents.views() };
    this.subagents = new SubagentFold(this.subagentStops);
    // Seed native harness ids (restart-retired too) first so an echoed root isn't made its reporter's child.
    seedRoots(this.subagents, this.summary);
    this.pendingPermission = undefined;
    this.waitingPermissions = new Map();
    this.pendingSecret = undefined;
    const opener = this.turnOpener;
    // A kept opener stays; refold opens its own.
    if (frozenBefore === undefined) {
      if (opener && (events[0]?.seq ?? Number.POSITIVE_INFINITY) <= opener.seq) this.turnOpener = undefined;
      // Drawn first, but neither firstSeq nor lastSeq moves: older pages still load from the held history.
      else if (opener && opener.seq <= through) this.reduce(opener);
      // Then records a shed held aside (`splits`): held again ones are theirs; one only paged below stays aside.
      const aside: EventRecord[] = [];
      for (const [id, split] of this.splits) {
        split.aside = split.aside.filter((event) => !holdsSeq(events, event.seq));
        if (split.aside.length === 0) this.splits.delete(id);
        else aside.push(...split.aside);
      }
      for (const event of aside.sort((a, b) => a.seq - b.seq)) if (event.seq <= through) this.reduce(event);
    }
    for (const event of events) {
      this.lastSeq = Math.max(this.lastSeq, event.seq);
      this.firstSeq = this.firstSeq === undefined ? event.seq : Math.min(this.firstSeq, event.seq);
      this.reduce(event);
    }
    // Older pages load from the oldest held; "New since you looked" above the cut stays (no
    // reply crosses turns), past it is re-placed.
    if (frozenBefore !== undefined) this.firstSeq = Math.min(this.firstSeq ?? Infinity, this.events[0]!.seq);
    // Kept local rows (failed/sending) go last.
    this.rows.placeLocalLast();
    this.rows.keepSame(previous);
    // Kept-tail reopen: reuse `leftRows` objects, not frames (off screen).
    if (this.revisitRows) this.rows.keepSame(this.revisitRows);
    // A rail jump (`jumpNewer`, `jumpWindow`) keeps no frames: matching them cost ~100 ms
    // (bench/chat-fast-scroll.bench.ts, rail_click_paint p95).
    const replaced = this.windowReplaced;
    this.windowReplaced = false;
    this.rows.adoptFrames(replaced ? NO_ROWS : previous);
  }

  /// Keeps live summary, queue, permission; reapplies events after replayAfterSeq. `changedFrom`:
  /// `rebuild`.
  private rebuildKeepingLiveState(
    replayAfterSeq?: number,
    changedFrom = replayAfterSeq === undefined ? undefined : replayAfterSeq + 1,
  ): void {
    const summary = this.summary;
    // Restore limitsSeq with the summary's limit, else the reapply of a missed `limits` is refused.
    const limitsSeq = this.limitsSeq;
    const limitsVersion = this.limitsVersion;
    const queue = this.queue;
    const permission = this.pendingPermission;
    const waiting = this.waitingPermissions;
    const secret = this.pendingSecret;
    this.rebuild(changedFrom);
    this.summary = summary;
    this.limitsSeq = limitsSeq;
    this.limitsVersion = limitsVersion;
    this.queue = queue;
    this.pendingPermission = permission;
    this.waitingPermissions = waiting;
    this.pendingSecret = secret;
    if (replayAfterSeq !== undefined)
      for (let at = firstHeldFrom(this.events, replayAfterSeq + 1); at < this.events.length; at += 1) {
        const event = this.events[at]!;
        if (event.dir === "mux") this.reduceLiveState(event);
      }
    this.dateTurnFromHost();
  }

  /// Live-state mux events.
  private reduceLiveState(event: EventRecord): void {
    const msg = event.msg ?? {};
    const sessionId = event.sessionId ?? this.selectedSessionId;
    if ((event.kind === "user_message" || event.kind === "queued") && typeof msg.promptId === "string")
      this.unsentTaken(msg.promptId);
    if (event.kind === "queue_updated") {
      // Edits keep place and sender: acpmux keeps provenance beside `editedBy` (hub/queue_edit.rs);
      // none (older acpmux) means the person's. A teammate keeps `person_message`.
      const id = String(msg.promptId ?? "");
      // Even before the row: pages may start late.
      if (id) this.queueAuthors.set(id, promptAuthor(msg) ?? null);
      if (id) this.queueEdited.add(id);
      const parts = recordedPromptParts(
        msg,
        this.optimisticPromptParts.get(id) ?? this.queue.find((entry) => entry.id === id)?.inlineParts,
      );
      this.optimisticPromptInputs.delete(id);
      this.optimisticPromptAttachments.delete(id);
      if (parts && this.optimisticPromptParts.has(id)) this.optimisticPromptParts.set(id, parts);
      this.queue = this.queue.map((entry) =>
        entry.id === id
          ? keepStopHold(
              queuedEntry(
                id,
                String(msg.text ?? ""),
                entry.next === true,
                false,
                recordImages(msg),
                queuedMessage(msg, this.incomingContext()),
                promptAuthor(msg),
                // Held parts (THE RULE, Hold).
                msg.awaitingOwner === true
                  ? recordedPromptParts(msg, undefined)
                  : (recordedPromptParts(msg, entry.inlineParts) ?? entry.inlineParts),
                undefined,
                // Guest edit: still held, new rev.
                holdOf(msg, entry),
              ),
              entry,
            )
          : entry,
      );
    } else if (event.kind === "queue_order" && Array.isArray(msg.order)) {
      const at = new Map(msg.order.map((id: unknown, index: number) => [String(id), index]));
      // Last send-now is next; it stops turn.
      const next = msg.next === true ? String(msg.promptId ?? "") : undefined;
      // Stops a running turn only while still queued (a replay's prompt already ran), not after Stop.
      if (next && this.turnOpen && !this.stopAffectsRunningTurn() && this.queue.some((entry) => entry.id === next))
        this.interrupting = next;
      this.queue = [...this.queue]
        .sort((a, b) => (at.get(a.id) ?? at.size) - (at.get(b.id) ?? at.size))
        .map((entry) =>
          next === undefined
            ? entry
            : keepStopHold(
                {
                  ...entry,
                  next: entry.id === next ? true : undefined,
                  sending: undefined,
                  heldByStop: undefined,
                },
                // Sent now, it is no longer held (hub/queue.rs `put_next`).
                entry.id === next ? undefined : entry,
              ),
        );
    } else if (event.kind === "queue_paused" || event.kind === "queue_resumed") {
      // Stop holds agents' messages (`reason: "stop"`, hub/cancel.rs) to next turn or resume (ids/all).
      const ids = (value: unknown) => (Array.isArray(value) ? new Set(value.map(String)) : undefined);
      // Failed turn: held steers draw as queued rows.
      if (event.kind === "queue_paused" && msg.reason !== "stop")
        for (const id of ids(msg.held) ?? [])
          if (this.steersOnStart.has(id)) {
            const queued = this.steersOnStart.get(id)!;
            this.reduceLiveState({ ...queued, msg: { ...queued.msg, steerOnStart: false } });
          }
      if (event.kind === "queue_paused" && msg.reason === "stop") {
        const held = ids(msg.held);
        if (held)
          this.queue = this.queue.map((entry) =>
            held.has(entry.id) && !entry.heldByStop ? { ...entry, heldByStop: true } : entry,
          );
      } else if (event.kind === "queue_resumed") {
        const resumed = ids(msg.promptIds);
        this.queue = this.queue.map((entry) => {
          if (!entry.heldByStop || (resumed && !resumed.has(entry.id))) return entry;
          const { heldByStop: _, ...released } = entry;
          return released;
        });
      }
    } else if (event.kind === "queued") {
      const id = String(msg.promptId ?? "");
      // Queued result draws (SuggestedTasks.tsx).
      if (this.queuedResult(msg, event.at)) return;
      // Queued bg finish draws only once its turn takes it (`bgDoneNotice`; Lucas, 2026-11-14).
      if (bgDoneNotice(msg)) return;
      const heldForStart = msg.steerOnStart === true || msg.afterCompaction === true;
      // A steer awaiting its turn stays put, then steers in (`steersOnStart`); so does the prompt
      // behind a running compaction (hub/queue.rs `afterCompaction`), never via the queue row (Leo,
      // 2026-11-29: "when you press enter, the stuff should just start playing").
      if (id && heldForStart) {
        this.startSteerPromptIds.add(id);
        if (this.optimisticPromptRows.has(id)) {
          this.steersOnStart.set(id, event);
          this.queueAuthors.set(id, promptAuthor(msg) ?? null);
          this.promptAccepts.get(id)?.();
          return;
        }
      } else if (id) {
        this.startSteerPromptIds.delete(id);
      }
      this.steersOnStart.delete(id);
      if (id) {
        this.dropDeferredSteer(id, String(msg.text ?? ""));
        this.queueAuthors.set(id, promptAuthor(msg) ?? null);
        // Unnamed (older acpmux): keep this pane's images.
        const named = recordImages(msg);
        // Held: its record's images, even none.
        const images =
          named.length || msg.awaitingOwner === true ? named : this.queue.find((entry) => entry.id === id)?.images;
        this.queue = [
          ...this.queue.filter((entry) => entry.id !== id),
          withSystem(
            queuedEntry(
              id,
              String(msg.text ?? ""),
              false,
              false,
              images,
              queuedMessage(msg, this.incomingContext()),
              promptAuthor(msg),
              msg.awaitingOwner === true
                ? recordedPromptParts(msg, undefined)
                : (recordedPromptParts(
                    msg,
                    this.optimisticPromptParts.get(id) ?? this.queue.find((entry) => entry.id === id)?.inlineParts,
                  ) ?? this.optimisticPromptParts.get(id)),
              subagentRetryNotice(String(msg.text ?? ""), msg),
              // Guest waits (QueuedMessageCard.tsx).
              holdOf(
                msg,
                this.queue.find((entry) => entry.id === id),
              ),
              // acpmux inbox notice (queuedMessages.ts).
              queuedInbox(msg, this.incomingContext()),
            ),
            // acpmux's own prompt, not a steer row.
            systemKindOf(msg),
          ),
        ];
      }
      // acpmux queued it: queue row shows, composer frees.
      if (id && this.optimisticPromptRows.has(id)) {
        const rowId = settleOptimisticPrompt(this.rows, this.optimisticPromptRows, msg);
        if (rowId) this.rows.forgetSentPlace(rowId);
        this.optimisticPromptTexts.delete(id);
        this.queuedSends.add(id);
        // A `failLostPrompt` row is queue's now.
        this.setDelivery(id, { state: "delivered", acceptedAt: event.at });
        this.promptAccepts.get(id)?.();
      } else if (id && !heldForStart) {
        const queuedRowId = this.promptRowKeys.get(id);
        if (queuedRowId) this.rows.forgetSentPlace(queuedRowId);
      }
    } else if (event.kind === "queue_approved") {
      // Owner-approved guest prompt: normal now.
      const id = String(msg.promptId ?? "");
      this.queue = this.queue.map((entry) =>
        entry.id === id && entry.awaitingOwner ? { ...entry, awaitingOwner: undefined } : entry,
      );
    } else if (
      event.kind === "queue_removed" ||
      event.kind === "dequeued" ||
      event.kind === "prompt_refused" ||
      event.kind === "queue_declined"
    ) {
      const id = String(msg.promptId ?? "");
      this.queue = this.queue.filter((entry) => entry.id !== id);
      const wasLiveStartSteer = this.steersOnStart.delete(id);
      const wasStartSteer = this.startSteerPromptIds.delete(id) || wasLiveStartSteer;
      // A held steer refused or withdrawn never runs: its bubble fails with Retry, or goes.
      if (wasLiveStartSteer && event.kind !== "dequeued") {
        if (event.kind === "prompt_refused") this.failStartSteer(id, refusalMessage(msg, false));
        else {
          const rowId = settleOptimisticPrompt(this.rows, this.optimisticPromptRows, msg);
          if (rowId) this.rows.forgetSentPlace(rowId);
          this.optimisticPromptTexts.delete(id);
        }
      }
      if (event.kind === "dequeued" && !wasStartSteer && id) {
        const queuedRowId = this.promptRowKeys.get(id);
        if (queuedRowId) this.rows.forgetSentPlace(queuedRowId);
      }
      this.queueAuthors.delete(id);
      this.queueEdited.delete(id);
      if (event.kind === "queue_removed" && id)
        this.queueWithdrawn = [...this.queueWithdrawn.filter((each) => each !== id), id].slice(-QUEUE_WITHDRAWN_KEPT);
      // Dropped send-now: turn ends as is.
      if (event.kind !== "dequeued") {
        if (id === this.interrupting) this.interrupting = undefined;
        if (id === this.awaiting) this.dropContinuation(id);
      }
    } else if (event.kind === "permission_request") {
      const asked = msg.permissionId
        ? questionFromPermission({
            permissionId: String(msg.permissionId),
            session: event.sessionId ?? "",
            request: msg.request,
          })
        : undefined;
      if (asked) this.askedQuestions.set(asked.id, asked);
      this.openQuestions.add(String(msg.permissionId ?? `permission-${event.seq}`));
      this.markAwaitingPermission(msg.request?.toolCall?.toolCallId);
      this.applyPermission({ ...msg, sessionId: event.sessionId });
      // Single answered card leaves a receipt.
      const card = this.pendingPermission;
      if (!asked && card && card.permissionId === String(msg.permissionId ?? ""))
        this.askedPermissions.set(card.permissionId, card);
    } else if (event.kind === "permission_decision") {
      if (sessionId) {
        const permissionId = String(msg.permissionId ?? "");
        const permission =
          this.askedPermissions.get(permissionId) ??
          this.groupedPermissions.get(permissionId) ??
          this.waitingPermissions.get(permissionId) ??
          (this.pendingPermission?.permissionId === permissionId ? this.pendingPermission : undefined);
        const decision = permission && permissionDecision(permission, msg.outcome);
        if (permission?.plan && decision && (decision.kind === "allowed" || decision.kind === "allowedAlways"))
          approvePlan(sessionId, permission.plan);
      }
      this.recordQuestion(event, msg);
      this.recordPermission(event, msg);
      if (msg.permissionId) this.groupedPermissions.delete(String(msg.permissionId));
      else this.groupedPermissions.clear();
      if (msg.permissionId) this.openQuestions.delete(String(msg.permissionId));
      else this.openQuestions.clear();
      if (msg.permissionId) this.waitingPermissions.delete(String(msg.permissionId));
      else this.waitingPermissions.clear();
      if (!msg.permissionId || this.pendingPermission?.permissionId === msg.permissionId)
        this.pendingPermission =
          this.nextWaitingPermission() ??
          (this.permissions.state.supported ? undefined : [...this.groupedPermissions.values()].at(-1));
    } else if (event.kind === "permission_auto") {
      if (sessionId) {
        const permission = permissionFromMessage({ ...msg, sessionId }, sessionId);
        const optionId = typeof msg.optionId === "string" ? msg.optionId : undefined;
        const decision =
          permission && optionId ? permissionDecision(permission, { outcome: "selected", optionId }) : undefined;
        const optionAllowed =
          decision?.kind === "allowed" ||
          decision?.kind === "allowedAlways" ||
          (decision === undefined && msg.chatAllowance === true);
        const autoApproved = msg.cancelled !== true && (typeof msg.fullAccess === "string" || optionAllowed);
        if (autoApproved && permission?.plan) approvePlan(sessionId, permission.plan);
      }
      if (typeof msg.fullAccess === "string") this.recordFullAccess(event, msg);
    } else if (event.kind === "secret_request")
      this.pendingSecret = {
        secretId: String(msg.secretId ?? ""),
        name: String(msg.name ?? ""),
        reason: String(msg.reason ?? ""),
      };
    else if (event.kind === "elevation_request")
      this.pendingSecret = {
        secretId: String(msg.secretId ?? ""),
        name: "sudo",
        reason: String(msg.reason ?? ""),
        elevation: {
          argv: Array.isArray(msg.argv) ? msg.argv.map(String) : [],
          host: String(msg.host ?? ""),
          ...(typeof msg.timeoutSecs === "number" ? { timeoutSecs: msg.timeoutSecs } : {}),
        },
      };
    else if (event.kind === "secret_decision" || event.kind === "elevation_decision") {
      if (this.pendingSecret?.secretId === msg.secretId) this.pendingSecret = undefined;
    } else if (event.kind === "permission_group" || event.kind === "permission_chat_allowance")
      void this.permissions.refresh().catch(() => {});
    else if (event.kind === "status") this.summary = { ...this.summary, status: msg.status };
    // The chat's plan usage limits after a harness report changed them (acpmux
    // hub/permissions.rs), whole and already merged: the composer's plan ring moves at once, not
    // at the next attach. A record the attach detail already holds is not applied again.
    else if (event.kind === "usage_limits" && "usageLimits" in (msg ?? {})) {
      if (event.seq && event.seq <= this.usageLimitsSeq) return;
      this.summary = { ...this.summary, usageLimits: msg.usageLimits ?? undefined };
      if (event.seq) this.usageLimitsSeq = event.seq;
    }
    // The chat's sub-session limits changed (acpmux hub/subsessions.rs: the person, or an ancestor).
    else if (event.kind === "subsession" && msg.event === "limits" && msg.limits && typeof msg.limits === "object") {
      if (event.seq && event.seq <= this.limitsSeq) return;
      this.summary = { ...this.summary, subsessionLimits: msg.limits };
      if (event.seq) this.limitsSeq = event.seq;
      this.limitsVersion += 1;
    }
  }

  /// Whether a send-now (`interrupting`) or this pane's earlier Stop is ending the turn.
  private stopAffectsRunningTurn(): boolean {
    return (
      this.stopAfterSeq !== undefined &&
      !this.stopSuperseded &&
      (this.runningTurnId === undefined || this.stopTurnId === this.runningTurnId)
    );
  }

  /// After a turn-bound Stop, another turn (even id-less) ends its hold.
  private stopSeesTurnOpen(event: EventRecord, turnId: string | undefined, opensNewTurn: boolean): void {
    for (const known of [this.runningTurnId, this.stopTurnId])
      if (known !== undefined && known !== turnId) this.supersededTurns.add(known);
    if (this.stopAfterSeq === undefined || event.seq <= this.stopAfterSeq) return;
    if (this.stopTurnId !== undefined) {
      if (turnId !== this.stopTurnId) this.stopSuperseded = true;
      return;
    }
    // Id-less Stop: a later opener is new, unless Stop preceded its own turn's first opener.
    if (!opensNewTurn) return;
    if (this.stoppedTurnOpener === "pending" && !this.stopOpenerSeen) this.stopOpenerSeen = true;
    else this.stopSuperseded = true;
  }

  /// `background_turn`: started draws the line rows fold under (`inBackground`); ended
  /// tells if quiet, per acpmux.
  private reduceBackgroundTurn(event: EventRecord, msg: Record<string, unknown>): void {
    const record = backgroundTurnRecord(msg);
    if (!record) return;
    const { state, ...turn } = record;
    const id = backgroundTurnRowId(turn.id);
    const existing = this.rows.get(id);
    // Background and real turns never share text, calls or plan rows. Replies split by acpmux segment
    // (background ones carry "-", hub/stream.rs). A background row ends at its end, unless a prompt
    // ended it (reason "prompt"): a still-streaming message goes on above it, never settled mid-sentence (Leo,
    // 2026-11-22 08:25Z: "ok, well. this happened again. you need to help decide what goes on in this
    // case and perfect it.").
    const streamingRow = this.streamingAssistant;
    const stampedRow = streamingRow !== undefined && this.streamingSegment?.row === streamingRow;
    const promptCut = state === "ended" && turn.reason === "prompt" && this.streamingAssistantMessageId !== undefined;
    const stamped = stampedRow && (promptCut || this.rows.get(streamingRow)?.inBackground === undefined);
    if (!stamped) this.pauseAssistantSegment();
    this.streamingActivity = undefined;
    // Close the subagent group too.
    this.subagents.closeBatch();
    if (state === "started") {
      // Older page, start after end: keep end.
      const { ended, hasRows } = this.rows.openBackground(turn.id, event.seq);
      if (existing) return;
      const attached = this.attachReaction(turn);
      const source = this.backgroundSource(turn, id);
      this.rows.set(id, {
        id,
        version: 1,
        at: event.at,
        seq: event.seq,
        kind: BACKGROUND_TURN,
        background: {
          ...turn,
          ...ended,
          ...(hasRows && { hasRows: true as const }),
          ...(attached && { attached: true as const }),
          ...(source && { source }),
        },
      });
      if (ended) this.settleReaction(turn.id);
      return;
    }
    this.rows.closeBackground(event.seq, turn);
    if (!existing) return;
    const hasRows = existing.background?.hasRows;
    // The started record's cause and where its reply went stay.
    this.rows.set(id, {
      ...existing,
      version: existing.version + 1,
      background: { ...existing.background, ...turn, ...(hasRows && { hasRows }) },
    });
    this.settleReaction(turn.id);
  }

  /// Cites `cause.origin`'s command and helper (Leo, 2026-11-05: "cite the helper/add atribution
  /// ... and display the actual code in the raw"); later updates fill in (`citeBackground`).
  private backgroundSource(turn: AcpmuxBackgroundTurn, line: string): AcpmuxBackgroundSource | undefined {
    const origin = turn.cause?.origin;
    if (!origin) return undefined;
    const lines = this.sourceLines.get(origin);
    if (!lines) this.sourceLines.set(origin, [line]);
    else if (!lines.includes(line)) lines.push(line);
    return this.taskSource(origin);
  }

  private taskSource(origin: string): AcpmuxBackgroundSource | undefined {
    const id = this.toolRows.get(origin) ?? this.callRow(origin);
    const tool =
      id === undefined ? undefined : this.rows.get(id)?.items?.find((item) => item.tool?.id === origin)?.tool;
    const known = this.backgroundSources.get(origin);
    const command = tool?.command || known?.command;
    const inferred = !known?.command && known?.description === command?.trim() ? undefined : known?.description;
    const description = backgroundCallLabel(tool, command, inferred || undefined);
    const source: AcpmuxBackgroundSource = {
      ...(command && { command }),
      ...(description && { description }),
      ...(known?.ownerId && { ownerId: known.ownerId }),
      ...(known?.ownerTitle && { ownerTitle: known.ownerTitle }),
    };
    return Object.keys(source).length > 0 ? source : undefined;
  }

  /// Shell update, cited on its turn's line.
  private citeBackground(task: BackgroundUpdate): void {
    const heard: AcpmuxBackgroundSource = {
      ...(task.description && { description: task.description }),
      ...(task.command && { command: task.command }),
      ...(task.ownerId && { ownerId: task.ownerId }),
      ...(task.ownerTitle && { ownerTitle: task.ownerTitle }),
    };
    if (Object.keys(heard).length === 0) return;
    const prior = this.backgroundSources.get(task.toolCallId);
    // Per-process call ids repeat (cx-jzhka): a new command under one is a new task, inheriting nothing.
    const reused = task.state === "running" && !!prior?.command && !!task.command && prior.command !== task.command;
    const source = reused ? heard : { ...prior, ...heard };
    if (!task.description && !prior?.command && task.command && prior?.description === task.command.trim())
      source.description = null;
    this.backgroundSources.set(task.toolCallId, source);
    if (reused) {
      this.sourceLines.delete(task.toolCallId);
      return;
    }
    const lines = this.sourceLines.get(task.toolCallId);
    if (!lines?.length) return;
    const cited = this.taskSource(task.toolCallId);
    if (!cited) return;
    for (const id of lines) {
      const row = this.rows.get(id);
      if (!row?.background) continue;
      const before = row.background.source;
      if (
        before &&
        before.command === cited.command &&
        before.description === cited.description &&
        before.ownerId === cited.ownerId &&
        before.ownerTitle === cited.ownerTitle
      )
        continue;
      this.rows.set(row.id, { ...row, version: row.version + 1, background: { ...row.background, source: cited } });
    }
  }

  /// Leo, 2026-11-03: "there's like... background tasks worth responding to and not worth
  /// responding to". Per backgroundReaction.experiment.ts arm, puts a task's end on its call;
  /// failures keep a line. True if found.
  private attachReaction(turn: AcpmuxBackgroundTurn): boolean {
    const cause = turn.cause;
    if (!cause?.origin || cause.weight === "failure") return false;
    if (!reactsOnCall(experimentArm(backgroundReactionLook))) return false;
    // Only live results are new (ReactionMark.tsx). A later end keeps an earlier new mark; an older
    // page never overrides a newer end.
    const prior = this.reactions.get(cause.origin)?.reaction;
    if (prior && this.foldingBelow !== undefined) {
      this.reactionOrigins.set(turn.id, cause.origin);
      return true;
    }
    const fresh = prior?.fresh || (cause.weight === "result" && this.foldingBelow === undefined);
    const reaction: AcpmuxBackgroundReaction = {
      turn: turn.id,
      weight: cause.weight,
      ...(fresh && { fresh: true }),
      ...(cause.status === "interim" && { interim: true }),
    };
    if (!this.react(cause.origin, reaction)) return false;
    this.reactionOrigins.set(turn.id, cause.origin);
    return true;
  }

  /// A background turn that ended: its reply never goes onto the call its reaction is on, nor onto
  /// the subagent's line. Any words it said are the main agent's own turn (`ownTurn`), drawn at the
  /// reply column with its own footer, however short or quiet (Leo, 2026-11-08: "the text in this
  /// situation isn't from the subagent?"; 2026-11-09: "your response was weirdly folded into the
  /// rende?", on a one-line reply drawn muted inside "Subagent finished"). The call keeps only its
  /// mark (`attachReaction`). A failure's turn takes no call, but its line is a notification row
  /// too: a quiet one that said something keeps its named line over its words, which draw as the
  /// agent's own (backgroundTurns.ts `headsBackground`), never folded inside the line.
  private settleReaction(turn: string): void {
    const id = backgroundTurnRowId(turn);
    const row = this.rows.get(id);
    const line = row?.background;
    if (!row || !line || line.ownTurn) return;
    // bg-done folds under its line (bgDoneNotice.ts; Lucas, 2026-11-14).
    if (turn.startsWith("bg-done-")) return;
    if (!this.reactionOrigins.has(turn) && line.cause?.weight !== "failure") return;
    if (line.quiet !== true && line.cause?.weight !== "silent") return;
    if (saysNothing(this.rows.backgroundReply(turn))) return;
    this.rows.set(id, { ...row, version: row.version + 1, background: { ...line, ownTurn: true } });
  }

  /// Puts `reaction` on call `origin`'s row or subagent done line; true if found. Bumps version.
  private react(origin: string, reaction: AcpmuxBackgroundReaction): boolean {
    // Row via `toolRows`, a past reaction, else a scan (a newer prompt forgot it): once per
    // background turn, never per token.
    const id = this.toolRows.get(origin) ?? this.reactions.get(origin)?.row ?? this.callRow(origin);
    const row = id === undefined ? undefined : this.rows.get(id);
    const index = row?.items?.findIndex((item) => item.tool?.id === origin) ?? -1;
    if (row && index >= 0) {
      const items = [...row.items!];
      const item = items[index]!;
      items[index] = { ...item, tool: { ...item.tool!, reaction } };
      this.rows.set(row.id, { ...row, version: row.version + 1, items }, true);
    } else if (this.subagents.react(origin, reaction)) this.takeSubagentRows();
    else return false;
    this.reactions.set(origin, { reaction, ...(row && index >= 0 && { row: row.id }) });
    if (reaction.fresh) this.freshReactions.add(origin);
    else this.freshReactions.delete(origin);
    return true;
  }

  /// Keep running calls across a prompt.
  private carryOpenCalls(): void {
    for (const [callId, rowId] of this.toolRows) {
      const tool = this.rows.get(rowId)?.items?.find((item) => item.tool?.id === callId)?.tool;
      if (tool && (tool.status === "pending" || tool.status === "in_progress")) this.openCalls.set(callId, rowId);
    }
  }

  /// The newest activity row that holds call `origin`.
  private callRow(origin: string): string | undefined {
    let found: string | undefined;
    for (const row of this.rows.values())
      if (row.kind === "activity" && row.items?.some((item) => item.tool?.id === origin)) found = row.id;
    return found;
  }

  /// A prompt sees fresh results.
  private seeReactions(): void {
    const fresh = this.freshReactions;
    this.freshReactions = new Set();
    for (const origin of fresh) {
      const reaction = this.reactions.get(origin)?.reaction;
      if (!reaction?.fresh) continue;
      const { fresh: _, ...seen } = reaction;
      this.react(origin, seen);
    }
  }

  private turnStopCause(event: EventRecord): SubagentStopReason | undefined {
    if (this.interrupting !== undefined) return "sendNow";
    if (this.stopAffectsRunningTurn() && event.seq > this.stopAfterSeq!) return "user";
    return undefined;
  }

  /// Stop is answered only by its turn's turn_result, or legacy turn_end/turn_error naming it
  /// (any, if id-less).
  private stopAnswered(event: EventRecord): void {
    if (this.stopAfterSeq === undefined || event.seq <= this.stopAfterSeq) return;
    const turnId = typeof event.msg?.turnId === "string" && event.msg.turnId ? event.msg.turnId : undefined;
    // Legacy turn_end alone answers an id-less Stop or one it names; else wait for the result.
    const legacyEnd =
      (event.kind === "turn_end" || event.kind === "turn_error") &&
      (this.stopTurnId === undefined || turnId === this.stopTurnId);
    if (event.kind !== "turn_result" && !legacyEnd) return;
    if (this.stopTurnId !== undefined && turnId !== this.stopTurnId) return;
    this.clearStop();
  }

  /// Post-Stop openings are new, unless Stop preceded the first (`stoppedTurnOpener`, replays too).
  private stoppingOpens(event: EventRecord): void {
    if (this.stoppingAfterSeq === undefined || event.seq <= this.stoppingAfterSeq) return;
    const turnId = typeof event.msg?.turnId === "string" ? event.msg.turnId : undefined;
    if (turnId && this.stoppedTurnId && turnId !== this.stoppedTurnId) {
      this.stoppingEnded();
      return;
    }
    if (turnId) {
      this.stoppedTurnId = turnId;
      // Bind the id before running so repeat Stop/send-now match.
      if (this.stoppedTurnOpener === "pending" && this.stopTurnId === undefined) this.stopTurnId = turnId;
    }
    if (this.turnOpen) return;
    if (this.stoppedTurnOpener === "pending") this.stoppedTurnOpener = event.seq;
    else if (this.stoppedTurnOpener === undefined || event.seq > this.stoppedTurnOpener) this.stoppingEnded();
  }

  private clearStop(): void {
    this.stopAfterSeq = undefined;
    this.stopSuperseded = false;
    this.stopOpenerSeen = false;
    this.stopTurnId = undefined;
  }

  private stoppingEnded(): void {
    this.stoppingAfterSeq = undefined;
    this.stoppedTurnOpener = undefined;
    this.stoppedTurnId = undefined;
    if (this.stopStallTimer !== undefined) {
      clearTimeout(this.stopStallTimer);
      this.stopStallTimer = undefined;
    }
    this.stopStallOwed = undefined;
  }

  /// A decided question stays as a compact record (choice or unanswered), redrawn on reload.
  private recordQuestion(event: EventRecord, msg: any): void {
    const id = msg.permissionId ? String(msg.permissionId) : undefined;
    const asked = id ? this.askedQuestions.get(id) : undefined;
    if (!id || !asked) return;
    this.askedQuestions.delete(id);
    const rowId = `question-${id}`;
    // Resync drew it; re-closing would split the streaming reply.
    if (this.rows.has(rowId)) return;
    const decided = decidedQuestion(asked, msg.outcome, msg.answeredBy);
    const replied = this.repliedWhileAsked.delete(id);
    const question = replied && declined(decided) ? inChat(decided) : decided;
    this.lastUnanswered = declined(question) ? { rowId, at: event.at } : undefined;
    this.closeSegment();
    this.rows.set(rowId, {
      id: rowId,
      version: 1,
      at: event.at,
      kind: QUESTION_RECORD,
      question,
      // What Copy reads.
      text:
        question.state.kind === "answered"
          ? summaryLines(question, question.state.answer).join("\n")
          : translate(cancelledKey(question), cancelledArgs(question)),
    });
  }

  /// The composer declines for a typed reply (App.tsx `withdrawForTypedReply`): "Answered in chat"
  /// even while it queues.
  markAnsweredInChat(permissionId: string): void {
    if (this.askedQuestions.has(permissionId)) this.repliedWhileAsked.add(permissionId);
  }

  /// Decline failed: a later Skip reads as one.
  unmarkAnsweredInChat(permissionId: string): void {
    this.repliedWhileAsked.delete(permissionId);
  }

  /// The person typed a prompt of their own: a waiting question, or one declined just before, was
  /// answered in the chat, not its card (Leo, 2026-11-07: "what happens if they respond
  /// to it in another way, right?"). The composer hat declines first, then sends (App.tsx
  /// `withDeclineThenReply`'s `withdrawForTypedReply`); a steered prompt comes before. Its record reads
  /// "Answered in chat", also on reload.
  /// `notice` with each thread's sender claims (`sender_claim`), by prompt ids.
  private withSentFrom(notice: InboxNotice): InboxNotice {
    if (this.sentFromPrompts.size === 0) return notice;
    return {
      threads: notice.threads.map((thread) => {
        const claims = thread.promptIds.flatMap((id) => {
          const from = this.sentFromPrompts.get(id);
          return from ? [[id, from] as const] : [];
        });
        return claims.length ? { ...thread, sentFrom: { ...thread.sentFrom, ...Object.fromEntries(claims) } } : thread;
      }),
    };
  }
  private answeredInChat(event: EventRecord): void {
    // One reply answers one question: the oldest waiting, the one the card shows. Others stay,
    // so a later Skip or Stop still reads as such.
    const card = this.askedQuestions.keys().next();
    if (!card.done) this.repliedWhileAsked.add(card.value);
    const last = this.lastUnanswered;
    this.lastUnanswered = undefined;
    if (!last || event.at - last.at > ANSWERED_IN_CHAT_MS) return;
    const row = this.rows.get(last.rowId);
    if (!row?.question || !declined(row.question)) return;
    const question = inChat(row.question);
    this.rows.set(row.id, {
      ...row,
      version: row.version + 1,
      question,
      text: translate(cancelledKey(question), cancelledArgs(question)),
    });
  }

  /// An answered single permission card leaves a one-line receipt: "Allowed: Run npm test", or
  /// Denied, Always allowed, Not answered.
  private recordPermission(event: EventRecord, msg: any): void {
    const id = msg.permissionId ? String(msg.permissionId) : undefined;
    const asked = id ? this.askedPermissions.get(id) : undefined;
    if (!id || !asked) return;
    this.askedPermissions.delete(id);
    const rowId = `permission-${id}`;
    // Resync drew it; re-closing would split the streaming reply.
    if (this.rows.has(rowId)) return;
    const decision = permissionDecision(asked, msg.outcome);
    // An approval reads on the call it approved ("Approved" at the row's edge), not as a loose
    // line with the raw command (Leo, 2026-11-02). A call not drawn here keeps the line.
    if ((decision.kind === "allowed" || decision.kind === "allowedAlways") && this.markApproved(asked.toolCallId))
      return;
    this.closeSegment();
    this.rows.set(rowId, {
      id: rowId,
      version: 1,
      at: event.at,
      kind: PERMISSION_RECORD,
      permission: asked,
      decision,
      ...(answeredBy(msg.answeredBy) && { answeredBy: answeredBy(msg.answeredBy) }),
      // What Copy reads; the row draws its words in the pane's current language.
      text: translate(DECISION_TEXT[decision.kind], {
        action: asked.title?.trim() || translate("permission.required"),
        option: decision.kind === "answered" ? decision.option : "",
      }),
    });
  }

  /// An ask a chat in its highest mode answered unasked (acpmux hub/permissions.rs
  /// `full_access_allow`: Claude Code's guards in bypassPermissions, any plain tool ask) leaves
  /// the receipt line a card would, with that harness's native mode label.
  private recordFullAccess(event: EventRecord, msg: any): void {
    const permission = permissionFromMessage({ ...msg, sessionId: event.sessionId }, this.selectedSessionId ?? "");
    if (!permission) return;
    const rowId = `permission-${permission.permissionId}`;
    // Already drawn (a resync replays live records after its rebuild).
    if (this.rows.has(rowId)) return;
    // Asked of nobody: in Bypass permissions or Full access, a mode's own approval draws nothing;
    // the call's row says what ran (Leo, 2026-11-02, on "Approved: cd /tmp; for i in 1 2 3; do gh
    // issue create … (Bypass permissions)": "but what's going on with these?"). Only a card the
    // person saw, settled by switching to that mode, is noted, on its call.
    if (!this.askedPermissions.has(permission.permissionId)) return;
    if (this.markApproved(permission.toolCallId)) return;
    this.closeSegment();
    const mode = harnessModeName(this.summary?.family, this.summary?.harness, msg.fullAccess);
    this.rows.set(rowId, {
      id: rowId,
      version: 1,
      at: event.at,
      kind: PERMISSION_RECORD,
      permission,
      decision: { kind: "fullAccess", mode },
      text: translate(DECISION_TEXT.fullAccess, {
        action: permission.title?.trim() || translate("permission.required"),
        mode,
      }),
    });
  }

  /// Marks tool call `callId` approved on its row ("Approved" at its edge); false when this page
  /// draws no such call, so the caller keeps its receipt line.
  private markApproved(callId: string | undefined): boolean {
    const id = callId === undefined ? undefined : this.toolRows.get(callId);
    const row = id ? this.rows.get(id) : undefined;
    const index = row?.items?.findIndex((item) => item.tool?.id === callId) ?? -1;
    if (!row?.items || index < 0) return false;
    const item = row.items[index]!;
    if (item.tool!.approved) return true;
    const items = [...row.items];
    items[index] = { ...item, tool: { ...item.tool!, approved: true } };
    this.rows.set(row.id, { ...row, version: row.version + 1, items }, true);
    return true;
  }

  /// Text and tool fold before a record close, as a tool call's would: work after an answer draws
  /// below its record.
  private closeSegment(): void {
    this.endAssistantSegment();
    this.streamingActivity = undefined;
  }

  /// Removes tool call `callId` from its row, and the row too if it held only that.
  private dropToolItem(callId: string): void {
    const id = this.toolRows.get(callId);
    if (id === undefined) return;
    this.toolRows.delete(callId);
    const row = this.rows.get(id);
    if (!row?.items) return;
    const items = row.items.filter((item) => item.tool?.id !== callId);
    if (items.length === 0) {
      this.rows.delete(id);
      if (this.streamingActivity === id) this.streamingActivity = undefined;
    } else
      this.rows.set(id, {
        ...row,
        version: row.version + 1,
        items,
        toolCount: items.filter((entry) => entry.kind === "tool" && !isCompletedPlumbingTool(entry.tool)).length,
      });
  }

  private takeSubagentRows(): void {
    for (const row of this.subagents.takeRows()) {
      // A late root seed can empty an emitted group (phantom root removed): drop the stale row
      // instead of leaving a blank disclosure.
      if (!row.subagents?.length) {
        this.rows.delete(row.id);
        continue;
      }
      // A new group ends the text and tool calls before it. A subagent's group is not a session
      // step: a message still being written continues in its row above (acpmux hub/stream.rs
      // `cuts_reply` cuts no reply at one either).
      if (!this.rows.has(row.id)) {
        this.pauseAssistantSegment();
        this.streamingActivity = undefined;
      }
      const previous = this.rows.get(row.id)?.subagents;
      const changed =
        row.subagents?.length !== previous?.length ||
        row.subagents?.some(
          (agent, index) =>
            agent.id !== previous?.[index]?.id ||
            agent.state !== previous?.[index]?.state ||
            agent.name !== previous?.[index]?.name,
        );
      const current = this.rows.current;
      if (!this.rows.has(row.id) && row.seq !== undefined) this.rows.current = row.seq;
      this.rows.set(row.id, row, changed ?? false);
      this.rows.current = current;
    }
  }

  /// A `prompt_suggestion` record: a string is the newest suggestion unless a turn runs (mid-turn
  /// is stale), null withdraws the shown one. A record older than the newest suggestion, prompt or
  /// turn start changes nothing.
  private heardSuggestion(value: unknown, seq: number): void {
    if (seq < this.suggestionSeq || seq < this.suggestionFence) return;
    this.suggestionSeq = seq;
    const text = typeof value === "string" ? value.trim() : "";
    this.promptSuggestion = text && !this.turnOpen ? { text, seq } : undefined;
  }

  /// A prompt or turn start at `seq` spends earlier suggestions.
  private suggestionFenced(seq: number): void {
    this.suggestionFence = Math.max(this.suggestionFence, seq);
    if (this.promptSuggestion && this.promptSuggestion.seq <= seq) this.promptSuggestion = undefined;
  }

  private forgetSuggestion(): void {
    this.promptSuggestion = undefined;
    this.suggestionSeq = 0;
    this.suggestionFence = 0;
  }

  private reduce(event: EventRecord): void {
    if (this.keptTurnEnd) this.reopenKeptTurn();
    this.rows.current = event.seq;
    // The chat's own thread is named in every turn (a Codex spawn's parent): it spans no cut.
    SubagentFold.namedIn(event, sessionUpdate(event), this.selectedSessionId, (id) => {
      if (this.subagents.isChatThread(id)) return;
      if (event.seq < (this.subagentFirstSeen.get(id) ?? Infinity)) this.subagentFirstSeen.set(id, event.seq);
      if (event.seq > (this.subagentLastSeen.get(id) ?? -Infinity)) this.subagentLastSeen.set(id, event.seq);
    });
    try {
      this.reduceEvent(event);
    } finally {
      this.rows.current = undefined;
      if (event.seq) this.rows.saw(event.seq);
    }
  }

  private reduceEvent(event: EventRecord): void {
    const msg = event.msg ?? {};
    const sessionId = event.sessionId ?? this.selectedSessionId;
    // acpmux recorded the prompt (ran or queued it): the host stops keeping it as unsent.
    if (
      event.dir === "mux" &&
      (event.kind === "user_message" || event.kind === "queued") &&
      typeof msg.promptId === "string"
    )
      this.unsentTaken(msg.promptId);
    if (event.dir === "mux" && event.kind === "prompt_refused") this.noticeRefusal(event, true);
    if (event.dir === "mux" && event.kind === NATIVE_HISTORY_KIND) {
      // Draws nothing: marks where older turns end. The oldest held is the seeded page's.
      const before = Number(msg.before);
      if (event.seq >= 1 && before > 0 && (this.nativeSeed === undefined || event.seq < this.nativeSeed.seq))
        this.nativeSeed = { seq: event.seq, before, mark: typeof msg.mark === "string" ? msg.mark : undefined };
      return;
    }
    const update = sessionUpdate(event);
    if (sessionId && update && (event.kind === "tool_call" || event.kind === "tool_call_update")) {
      const tool = String(update._meta?.claude?.tool ?? update.title ?? "").toLowerCase();
      const editing =
        update.kind === "edit" ||
        update.kind === "fileChange" ||
        update.kind === "delete" ||
        update.kind === "move" ||
        (Array.isArray(update.content) && update.content.some((item: any) => item?.type === "diff")) ||
        /(?:edit|write|patch|replace|notebookedit)/.test(tool);
      if (editing) rememberPlanEdit(sessionId, editPaths(update));
    }
    const resultTurnId =
      event.kind === "turn_result" && typeof msg.turnId === "string" && msg.turnId ? msg.turnId : undefined;
    if (event.dir === "mux" && ["turn_end", "turn_result", "turn_error"].includes(event.kind)) {
      const terminalTurnId = typeof msg.turnId === "string" && msg.turnId ? msg.turnId : undefined;
      // An end naming a turn is late if another named turn runs, or its turn ended (result came) or
      // a newer turn opened over it. A late end only settles its own Stop.
      const late =
        terminalTurnId !== undefined &&
        (this.runningTurnId !== undefined
          ? terminalTurnId !== this.runningTurnId
          : this.supersededTurns.has(terminalTurnId) || this.endedTurns.has(terminalTurnId));
      // Behind the compaction fence an end naming no turn cannot say which turn it closes.
      const ambiguous = this.compactionFenceSeq !== undefined && terminalTurnId === undefined;
      if (ambiguous || late) {
        // Acknowledge the old Stop first, before turn-scoped side effects (including foreground
        // subagents) see a result from a different turn.
        if (terminalTurnId !== undefined && terminalTurnId === this.stopTurnId) this.stopAnswered(event);
        return;
      }
    }
    if (sessionId && event.dir === "mux" && ["turn_end", "turn_result", "turn_error"].includes(event.kind)) {
      clearPlanScope(sessionId);
    }
    // Route child updates before session metadata's early returns: a helper's init or usage
    // belongs to it, like its text and tools.
    if (update) {
      // Keep a shell's command and helper before a helper's update goes to its subagent, so the
      // background turn its end starts can cite them (`citeBackground`).
      if (update.sessionUpdate === "background_task_update") {
        const task = backgroundTask(update, event.at);
        if (task) this.citeBackground(task);
      }
      this.subagents.cause = this.turnStopCause(event);
      this.subagents.chat = this.chatThread();
      this.subagents.session = this.selectedSessionId;
      this.subagents.harness = this.summary?.harness;
      if (this.subagents.reduce(event, update)) {
        const call = typeof update.toolCallId === "string" ? update.toolCallId : undefined;
        // A later command update can link a shell call to its recorded child session.
        if (call && this.subagents.isRun(call)) this.dropToolItem(call);
        this.takeSubagentRows();
        // An Agent call that drew its own row before acpmux named its subagent keeps that row so its
        // later updates (its end) reach it; held back, the row ran forever.
        const drewRow =
          call !== undefined &&
          update.sessionUpdate === "tool_call_update" &&
          this.toolRows.has(call) &&
          this.subagents.isSpawnCall(call);
        if (!drewRow) return;
      } else if (
        Array.isArray(event.msg?.params?._meta?.acpmux?.subagents) &&
        event.msg.params._meta.acpmux.subagents.length > 0
      ) {
        // Non-spawn tool calls that also update a subagent (Antigravity `send_message` waking a child)
        // draw their own row in the transcript while still publishing the subagent update.
        this.takeSubagentRows();
      }
    }
    if (update?.sessionUpdate === USAGE_KIND) {
      const used = Number(update.used);
      const size = Number(update.size);
      // `used` is the last call's prompt/context size. Only an explicitly reported generated count
      // goes on the running line; adding `used` recounted the whole context per tool step (5 × 100K
      // input became 500K, not 5K output). Reads stay apart in the split, for "in" and its hover.
      const timed = isCallUsage(update) ? modelCallTiming(update) : undefined;
      if (timed) this.timeModelCall(timed);
      const agUsage = isCallUsage(update) ? undefined : antigravityTurnUsage(update);
      if (isCallUsage(update) || agUsage !== undefined) {
        if (this.streamingAssistant !== undefined) {
          const row = this.rows.get(this.streamingAssistant);
          if (row?.streaming === true) {
            this.rows.set(row.id, { ...row, version: row.version + 1, streaming: false });
          }
        }
        const fromStore = this.chatRows.view(this.selectedSessionId);
        if (fromStore !== undefined) {
          for (const row of fromStore.rows) {
            if (row.kind === "assistant" && row.streaming === true && row.inBackground === undefined) {
              this.storeUsageSettled.set(row.id, row.text?.length ?? 0);
            }
          }
        } else if (this.selectedSessionId && this.chatRows.holds(this.selectedSessionId) && Number.isFinite(event.at)) {
          this.pendingStoreUsageAt = Math.max(this.pendingStoreUsageAt ?? 0, event.at);
        }
      }
      if (this.turnTokens !== undefined && isCallUsage(update)) {
        const output = callOutputTokens(update);
        if (output !== undefined) this.turnTokens += output;
        const split = callTokenSplit(update, output);
        this.turnTokenSplit = split && this.turnTokenSplit ? addSplit(this.turnTokenSplit, split) : undefined;
      } else if (agUsage !== undefined && (this.turnTokens !== undefined || this.turnOpen)) {
        const output = antigravityOutputTokens(agUsage);
        if (output !== undefined) this.turnTokens = Math.max(this.turnTokens ?? 0, output);
        const split = antigravityTokenSplit(update, agUsage, output);
        if (split) this.turnTokenSplit = this.turnTokenSplit ? maxSplit(this.turnTokenSplit, split) : split;
        else if (output !== undefined) this.turnTokenSplit = undefined;
      }
      if (Number.isFinite(used) && Number.isFinite(size) && size > 0) {
        const setup = usageSetup(update, used);
        // A new model window (model switch) makes the last /context's window stale until the next
        // arrives: the meter reads the model's own meanwhile (compactingUsage).
        if (this.usage && this.usage.size !== size && this.summary?.contextBreakdown)
          this.summary = { ...this.summary, contextBreakdown: undefined };
        // When the prompt cache lapses (unix ms), computed by acpmux from the last model request and
        // harness TTL; no value means no warm cache to show.
        const cacheExpiresAt = Number(update._meta?.acpmux?.cacheExpiresAt);
        this.usage = {
          used,
          size,
          ...(setup === undefined ? {} : { setup }),
          ...(Number.isFinite(cacheExpiresAt) && cacheExpiresAt > 0 ? { cacheExpiresAt } : {}),
        };
      }
      return;
    }
    if (update?.sessionUpdate === SUGGESTION_KIND) {
      this.heardSuggestion(update.suggestion, event.seq ?? 0);
      return;
    }
    if (update?.sessionUpdate === CONFIG_KIND) {
      // The event at attach's lastSeq may be newer than the options it names (acpmux numbers the
      // event before writing them): only earlier events are history.
      if (!Array.isArray(update.configOptions) || (event.seq && event.seq < this.configSeq)) return;
      this.summary = { ...this.summary, configOptions: update.configOptions, pendingEffort: undefined };
      if (event.seq) this.configSeq = event.seq;
      return;
    }
    // Claude Code's /context after a turn (acpmux claude_stdio) becomes the session detail's
    // `contextBreakdown`; before the detail arrives, the detail carries it. The update may carry
    // more (title, Claude Code facts), read below.
    const breakdown =
      update?.sessionUpdate === SESSION_INFO_KIND
        ? contextBreakdownOf(update?._meta?.acpmux?.contextBreakdown)
        : undefined;
    if (breakdown && this.summary) this.summary = { ...this.summary, contextBreakdown: breakdown };
    // Codex owns its goal lifecycle in `_meta.goal`; apply completion and clearing before the
    // session-start early return so the persistent strip follows the harness.
    if (
      update?.sessionUpdate === SESSION_INFO_KIND &&
      this.summary &&
      event.seq >= this.goalSeq &&
      Object.prototype.hasOwnProperty.call(update._meta ?? {}, "goal")
    ) {
      this.summary = { ...this.summary, goal: taskGoal(update._meta.goal) };
    }
    // A Cloud v2 chat's bridge says where its thread is (`_meta["cmux.cloud"]`: start stage, machine, its
    // terminal). The summary keeps the latest; such an update has nothing more to draw.
    const cloudV2 = update?.sessionUpdate === SESSION_INFO_KIND ? cloudV2Meta(update._meta) : undefined;
    // Included inference's status, when the bridge says it beside a refusal or its machines (cloudV2Inference.ts).
    if (update?.sessionUpdate === SESSION_INFO_KIND) cloudInference.hear(update._meta);
    if (cloudV2 && this.summary) {
      this.summary = { ...this.summary, cloudV2 };
      if (update.title === undefined) return;
    }
    // A breakdown-only update has nothing more to draw.
    if (breakdown && update.title === undefined && Object.keys(update._meta ?? {}).every((key) => key === "acpmux"))
      return;
    // Claude Code names its version and model on every turn's init line. Session Info keeps the
    // latest; the transcript draws a line only when a turn's model or route changed from the prior
    // turn, or, on the first, differs from the chat's model.
    const start =
      update?.sessionUpdate === SESSION_INFO_KIND
        ? sessionStartOf(update, { harness: this.summary?.harness, cwd: this.summary?.cwd })
        : undefined;
    if (start) {
      if (!this.latestStart || event.seq >= this.latestStart.seq) this.latestStart = { seq: event.seq, start };
      if (insertRunChange(this.runChanges, { seq: event.seq, at: event.at, start })) this.drawRunChanges();
      return;
    }
    if (event.dir === "mux") {
      // A stopped or completed turn, or a gone agent, ends subagents that would never report again.
      const left = subagentsLeft(event.kind, msg);
      this.subagents.cause = this.turnStopCause(event);
      if (left && this.subagents.stopRunning(left, event.at)) this.takeSubagentRows();
      if (event.kind === "race" && msg.parent === this.selectedSessionId && typeof msg.id === "string") {
        for (const listener of this.raceListeners) listener(msg as RaceRecord);
      } else if (event.kind === "claim_checks") {
        this.markClaims(msg);
      } else if (event.kind === BOOKMARKS_KIND) {
        // Another pane (or the TUI) marked a prompt: the minimap shows acpmux's marks.
        bookmarksHeard(event.sessionId ?? this.selectedSessionId, event.msg?.bookmarks);
      } else if (event.kind === "forked") {
        this.forkedAtSeq = event.seq;
        // Where the chat's history ends and the fork's begins, and from which chat (Leo, 2026-11-06:
        // "where did the forked chat even go??? what does it even have???"). One quiet line at the
        // cut; rows above are the chat's, through the fork turn.
        const parent =
          typeof msg.parentId === "string" ? this.sessions.find((s) => s.sessionId === msg.parentId) : undefined;
        const chat = parent ? sessionTitle(parent) : "";
        const fromHarness =
          (typeof msg.fromHarness === "string" && msg.fromHarness.trim()) ||
          (typeof parent?.harness === "string" && parent.harness.trim()) ||
          undefined;
        // A fork of a subagent (Fork with <model>… on its chips) names the subagent and its chat.
        const subagent = forkedSubagentName(msg);
        // The person's switch onto another harness's model (the model menu, `/continue`; acpmux marks it
        // `switch`): one line from which model to which (conversation/ModelSwitchLine.tsx), not "Forked
        // from" and the transcript note: the person switched models in their chat, not forked it. An
        // agent's fork onto another harness is a separate chat and keeps Forked from. The models are the
        // record's own: a chat's model now may be a later pick.
        const toHarness = typeof msg.harness === "string" && msg.harness.trim() ? msg.harness.trim() : undefined;
        if (!subagent && msg.switch === true && toHarness && fromHarness && toHarness !== fromHarness) {
          const text = (value: unknown) => (typeof value === "string" && value.trim() ? value.trim() : undefined);
          const fromModel = text(msg.fromModel);
          const toModel = text(msg.model);
          const modelSwitch = {
            from: { harness: fromHarness, ...(fromModel ? { model: fromModel } : {}) },
            to: { harness: toHarness, ...(toModel ? { model: toModel } : {}) },
          };
          const names = modelSwitchNames(modelSwitch);
          this.rows.set(`forked-from-${event.seq}`, {
            id: `forked-from-${event.seq}`,
            version: 1,
            at: event.at,
            kind: "notice",
            text: translate("notice.switchedModelsFromTo", names),
            modelSwitch,
            forkFromHarness: fromHarness,
          });
        } else {
          this.rows.set(`forked-from-${event.seq}`, {
            id: `forked-from-${event.seq}`,
            version: 1,
            at: event.at,
            kind: "notice",
            text: subagent
              ? parent
                ? translate("notice.forkedFromSubagent", { subagent, chat })
                : translate("notice.forkedFromSubagentGone", { subagent })
              : parent
                ? translate("notice.forkedFrom", { chat })
                : translate("notice.forkedFromGone"),
            // The chat's name links back (conversation/ForkedFromLine.tsx, #50086).
            ...(parent ? { forkedFrom: { parentId: parent.sessionId, chat } } : {}),
            ...(fromHarness ? { forkFromHarness: fromHarness } : {}),
          });
          // An agent that couldn't fork the chat reads its transcript instead; one line says so
          // (acpmux `hub/fork.rs`).
          if (msg.from === "transcript") {
            const id = `fork-note-${event.seq}`;
            const harness = typeof msg.harness === "string" ? msg.harness : "";
            this.rows.set(id, {
              id,
              version: 1,
              at: event.at,
              kind: "notice",
              text: translate("notice.forkFromTranscript", { harness }),
            });
          }
        }
      } else if (event.kind === "fork_start_failed") {
        // The fork's agent didn't start after the fork answered (acpmux `hub/fork.rs`); the first
        // prompt restarts it.
        const id = `fork-start-${event.seq}`;
        const reason = typeof msg.error === "string" && msg.error ? msg.error : undefined;
        this.rows.set(id, {
          id,
          version: 1,
          at: event.at,
          kind: "notice",
          text: reason ? translate("notice.forkStartFailedReason", { reason }) : translate("notice.forkStartFailed"),
        });
      } else if (event.kind === "failover") {
        // acpmux moved the chat to its fallback harness (`hub/turns.rs`); the turn goes on there.
        if (typeof msg.from === "string" && typeof msg.to === "string") {
          this.endAssistantSegment();
          this.lastNamedReply = undefined;
          this.streamingActivity = undefined;
          // The last harness's /context isn't the fallback's: acpmux drops it too.
          if (this.summary?.contextBreakdown) this.summary = { ...this.summary, contextBreakdown: undefined };
          const id = `failover-${event.seq}`;
          this.rows.set(id, {
            id,
            version: 1,
            at: event.at,
            kind: "failover",
            failover: { from: msg.from, to: msg.to },
          });
        }
      } else if (event.kind === "inbox" || event.kind === "inbox_triaged") {
        // A held surge's snapshot (acpmux's receiver): one row on the hat, not a row per message.
        this.surge = newerSurge(this.surge, surgeOfEvent(event.kind, msg, event.seq, event.at));
      } else if (event.kind === "recap") {
        this.recordRecap(event, msg);
      } else if (event.kind === "memory_offer") {
        // Facts acpmux offers to add to the project's instructions file after a turn where the person
        // corrected the agent: one card under that turn (conversation/MemoryOfferCard.tsx). A
        // resolution heard first (older page read later) settles it when drawn.
        const offer = this.supportsMemoryInbox ? memoryOfferFromRecord(msg) : undefined;
        if (offer) {
          const id = memoryRowId(offer.offerId);
          const early = this.memoryEarly.get(offer.offerId) ?? [];
          this.memoryEarly.delete(offer.offerId);
          const memory = early.reduce(settleMemoryOffer, offer);
          this.rows.set(id, { id, version: 1, at: event.at, kind: MEMORY_OFFER, memory });
        }
      } else if (event.kind === "memory_resolved") {
        // Some of an offer's facts settled (accepted or dismissed, here or on another client).
        const offerId = typeof msg.offerId === "string" ? msg.offerId : "";
        if (offerId) this.settleMemoryRow(offerId, msg);
      } else if (event.kind === "preset_approval_request") {
        // acpmux refused an agent start on another machine until the person approves its no-prompt
        // preset once: one card per preset and digest (conversation/PresetApprovalCard.tsx).
        const ask = presetApprovalAsk(msg);
        if (ask) this.applyPresetApprovals(this.presetApprovals.request(event.seq, event.at, ask));
      } else if (event.kind === "preset_approval_decision") {
        // The person answered (here or another window): the card for that preset and digest shown
        // before it closes; a late read may split a card it falls inside.
        const decision = presetApprovalDecision(msg);
        if (decision) this.applyPresetApprovals(this.presetApprovals.decide(event.seq, decision));
      } else if (event.kind === BACKGROUND_TURN_KIND) {
        this.reduceBackgroundTurn(event, msg);
      } else if (event.kind === "host_notice") {
        // Older daemons journaled every recovered sleep; recovery is silent now, so skip replaying
        // those diagnostics as pause notices.
        if (msg.source === "resume") return;
        // A line from outside the chat, e.g. cmux Cloud's after resizing the machine (acpmux
        // `server/host_notice.rs`): one muted notice where it happened.
        if (typeof msg.text === "string" && msg.text.trim()) {
          // What the agent does after the notice goes below it; a streaming reply keeps its words in
          // its row above.
          this.holdAssistantSegment();
          this.streamingActivity = undefined;
          const id = `host-notice-${event.seq}`;
          this.rows.set(id, { id, version: 1, at: event.at, kind: "notice", text: msg.text });
        }
      } else if (event.kind === "moved") {
        // acpmux moved the chat to another machine or cmux Cloud (`server/place_set.rs`): one
        // centered hairline divider where the handoff happened (`conversation/MovedDivider.tsx`).
        const moved = movedFromRecord(msg);
        if (moved) {
          this.holdAssistantSegment();
          this.streamingActivity = undefined;
          const id = `moved-${event.seq}`;
          this.rows.set(id, { id, version: 1, at: event.at, kind: "moved", moved });
        }
      } else if (event.kind === "policy_unenforced") {
        // The chat's policy is narrower than approve-all and its harness has no asking mode
        // (`hub/policy_mode.rs`): its agent runs without the asks the policy would answer.
        if (typeof msg.policy === "string") {
          const id = `policy-unenforced-${event.seq}`;
          // From the record alone, so a rebuild before the summary returns draws the same note: acpmux's
          // (unshown) reason says whether OpenCode's settings decide; family only if no reason.
          const opencode =
            typeof msg.reason === "string" ? msg.reason.startsWith("opencode") : this.summary?.family === "opencode";
          this.rows.set(id, {
            id,
            version: 1,
            at: event.at,
            kind: "policyUnenforced",
            policyUnenforced: {
              policy: msg.policy,
              why: opencode ? "ownSettings" : "noAskingMode",
            },
          });
        }
      } else if (event.kind === "subagent_retry") {
        // acpmux's step of a subagent's retry: whether it gave up (subagents/retryState.ts).
        this.subagents.reduceRetryStep(msg);
        this.takeSubagentRows();
      } else if (event.kind === PLAN_BUILD_KIND) {
        // A plan approval's builds (acpmux hub/plan_build.rs): their card, where approved.
        this.planBuilds.reduce(this.rows, event, msg);
      } else if (event.kind === "subsession" && msg.event === "limits") {
        // The chat's running limit changed: its summary's, not a child's card.
        this.reduceLiveState(event);
      } else if (event.kind === "subsession") {
        // A child an `acpmux run --parent` call of this chat started (acpmux #25019): that call's run;
        // its card stands for the call's row from now on.
        this.subagents.harness = this.summary?.harness;
        // A plan build's chat: its card's column says where it stands.
        this.planBuilds.child(this.rows, msg);
        const call = this.subagents.reduceChild(event, msg);
        if (call) this.dropToolItem(call);
        this.takeSubagentRows();
      } else if (event.kind === "sender_claim") {
        const from = sentFrom(msg);
        if (from) {
          this.sentFromPrompts.set(from.promptId, from);
          const rowId = this.promptRowKeys.get(from.promptId) ?? this.heldPromptRowKeys?.get(from.promptId);
          const row = rowId === undefined ? undefined : this.rows.get(rowId);
          if (
            row?.kind === "user" &&
            (!row.untyped || row.incoming?.kind === "message") &&
            row.promptId === from.promptId
          )
            this.rows.set(row.id, { ...row, version: row.version + 1, sentFrom: from });
          const noticeId = this.inboxClaimRows.get(from.promptId);
          const notice = noticeId === undefined ? undefined : this.rows.get(noticeId);
          if (notice?.incoming?.kind === "inbox")
            this.rows.set(notice.id, {
              ...notice,
              version: notice.version + 1,
              incoming: { ...notice.incoming, notice: this.withSentFrom(notice.incoming.notice) },
            });
        }
      } else if (event.kind === "session_offer") {
        // Off by default: off, an offer draws nothing (offer/offersShown.ts).
        const offer = offersShown() ? sessionOffer(msg) : undefined;
        if (offer) this.addOffer(offer, event.at);
      } else if (event.kind === "session_offer_decision") {
        this.answerOffer(msg);
      } else if (
        event.kind === "user_message" &&
        msg.steer === true &&
        typeof msg.promptId === "string" &&
        this.promptsShown.has(msg.promptId)
      ) {
        // The steer of a prompt already drawn below (it ran as that prompt): shown once, as the prompt.
      } else if (event.kind === "user_message") {
        // A background command's finish acpmux sent as a prompt: no prompt row; its turn draws as a
        // background turn, one line under the prior turn (`bgDoneNotice`).
        const bgDone = msg.steer === true ? undefined : bgDoneNotice(msg);
        if (msg.steer !== true) this.promptEndsBackground(event);
        // The continuation's raw instructions stay hidden; its provenance supplies only the attempt
        // marker. A new prompt clears it; a steer keeps the turn's marker.
        if (msg.steer !== true) this.autoResumedAttempt = autoResumeAttempt(msg);
        if (msg.steer !== true) this.cacheCompactPrompt = isCacheCompaction(msg);
        const promptId = typeof msg.promptId === "string" ? msg.promptId : undefined;
        if (msg.steer !== true) {
          this.suggestionFenced(event.seq ?? 0);
          const openedTurnId = typeof msg.turnId === "string" && msg.turnId ? msg.turnId : undefined;
          this.stopSeesTurnOpen(event, openedTurnId, true);
          this.runningTurnId = openedTurnId;
          // The fence covers the turn the forced Stop's next prompt started. A later explicit prompt's
          // unscoped boundaries are its own again, so its compactions can end.
          if (this.compactionFenceSeq !== undefined && event.seq > this.compactionFenceSeq)
            this.compactionFenceSeq = undefined;
          // A forced compaction result can follow the next prompt's echo: retire the old inferred row
          // before that prompt so the late boundary can't complete it or close the new turn.
          if (this.retiredCompactionTurnId !== undefined) {
            this.compactionFenceSeq = event.seq;
            this.settleCompactions(event.seq, false);
            this.retiredCompactionTurnId = undefined;
            this.retiredCompactionSeq = undefined;
          }
        }
        const text = typeof msg.text === "string" ? msg.text : undefined;
        const fallbackPromptId =
          promptId ??
          (text ? [...this.optimisticPromptTexts.entries()].find(([, value]) => value === text)?.[0] : undefined);
        // Capture queue metadata before acceptance removes its row: an older or capped user_message
        // may carry only text while the queue holds the paste/file parts.
        const knownParts = fallbackPromptId
          ? (this.optimisticPromptParts.get(fallbackPromptId) ??
            this.queue.find((entry) => entry.id === fallbackPromptId)?.inlineParts)
          : undefined;
        // Keep the optimistic row as the durable row: React keys rows by `id`, so replacing it with
        // `user-${event.seq}` would unmount the prompt when the echo arrives (and at turn start).
        const optimisticRowId = settleOptimisticPrompt(
          this.rows,
          this.optimisticPromptRows,
          { ...msg, promptId: fallbackPromptId },
          false,
        );
        if (fallbackPromptId) {
          this.optimisticPromptTexts.delete(fallbackPromptId);
          this.promptAccepts.get(fallbackPromptId)?.();
          // A prompt the pane queued that ran at once (the turn ended meanwhile).
          if (this.queue.some((entry) => entry.id === fallbackPromptId))
            this.queue = this.queue.filter((entry) => entry.id !== fallbackPromptId);
        }
        this.subagents.closeBatch();
        // Claude Code reads a steer once the reply being written ends: the rest of that reply streams
        // after the steer's row but stays in its row above, and the next message starts below
        // (cx-f51kv). A prompt landing mid-reply is the same: Claude Code woke on its own (background
        // task notice) and acpmux took the chat for idle, so it's no steer, yet the message continues.
        // Leo 2026-10-31: "why was i able to cut my prompt in between your messages? that's s***
        // rendering". A steer to an agent without message ids (Codex) keeps its text in the row until
        // its next step, the only place it reads the steer: a reply cut in two reads worse than a
        // steer's answer running on (Leo, 2026-11-05: "If your text is streaming, I shouldn't be able
        // to interrupt it"). A turn-opening prompt is answered from its first word, so without message
        // ids the text after it is that answer. A reply paused by its background turn's end (that end
        // came for this prompt) is held likewise: the rest goes on in its row above the prompt (Leo,
        // 2026-11-22 08:25Z: "ok, well. this happened again. you need to help decide what goes on in
        // this case and perfect it.").
        const overReply = msg.steer === true && this.streamingAssistant !== undefined;
        if (msg.steer === true || this.streamingAssistantMessageId || this.pausedReply) {
          this.holdAssistantSegment();
          if (this.lastNamedReply) this.lastNamedReply = { ...this.lastNamedReply, cutByActivity: false };
        } else {
          this.endAssistantSegment();
          this.lastNamedReply = undefined;
        }
        // A call id names a call within its prompt: an adapter numbering calls per process reuses ids
        // in a later prompt, whose call draws under that prompt (cx-jzhka). A steer splits a turn whose calls may still update.
        if (msg.steer !== true) {
          if (this.foldingBelow === undefined) this.carryOpenCalls();
          this.toolRows.clear();
          this.toolRowScopes.clear();
          this.planCalls.clear();
        }
        this.streamingActivity = undefined;
        // A task's result is not the person's prompt: it never enters prompt recall.
        const taskResult = offerResult(msg);
        const received = offersShown() ? taskResult : undefined;
        // Another agent's message or harness bookkeeping (conversation/incomingMessage.ts): the row keeps the
        // sender's words, or the typed prompt minus bookkeeping. Bookkeeping alone leaves an empty row drawing
        // nothing, so the answer stays its own turn (turns.ts). Retry resends as the agent got it (`resend`);
        // a notice is the harness's, so it offers no Retry.
        const raw = String(msg.text ?? "");
        // A prompt with no readable text and no image draws nothing, never an empty bubble: blank text, a record
        // without `text` (acpmux dropped it for size, paging.rs `fit`, keeping only `_meta`), or a textless steer.
        // It still starts a turn. Images alone keep the row. acpmux's own continuation of a failed turn or
        // subagent (automatic retry or the Retry button) is not the person's prompt and draws nothing
        // (subagents/retryState.ts). A prompt of only a document, audio, file or paste keeps its row: its
        // recorded parts draw with footer and Retry (UserBubble.tsx).
        const inlineParts = recordedPromptParts(msg, knownParts) ?? knownParts;
        const blank =
          !received &&
          (bgDone !== undefined ||
            isRetryContinuation(msg) ||
            isCacheCompaction(msg) ||
            (!raw.trim() &&
              promptImages(msg.images).length === 0 &&
              !inlineParts?.some((part) => part.kind !== "text")));
        const incoming = received
          ? undefined
          : blank
            ? ({ kind: "hidden" } as const)
            : incomingPrompt(raw, msg, this.incomingContext());
        // The person's message into a background finish's turn: what the agent writes next answers them, so
        // the finish's turn ends here (acpmux does the same, hub/background_turn.rs, reason `prompt`).
        // Leo, 2026-11-21, on an answer that never drew because the finish's turn closed over it:
        // "things dont get rendeed?".
        if (msg.steer === true && this.bgDoneTurns.size > 0 && incoming === undefined && !received)
          for (const id of Array.from(this.bgDoneTurns.keys())) this.endBgDoneTurn(event, id, "prompt");
        const shown =
          incoming?.kind === "message"
            ? {
                // A tool's notice keeps its title in the row text, so Find, Copy and export read it and a title-only
                // notice is no empty row.
                text: incoming.message.notice
                  ? noticeRowText(incoming.message.notice, incoming.message.text)
                  : incoming.message.text,
                incoming,
                resend: raw,
              }
            : incoming?.kind === "notice"
              ? { text: incoming.text, incoming }
              : incoming?.kind === "inbox"
                ? {
                    text: inboxText(incoming.notice),
                    incoming: { ...incoming, notice: this.withSentFrom(incoming.notice) },
                  }
                : incoming?.kind === "hidden"
                  ? { text: "", incoming }
                  : { text: incoming?.kind === "prompt" ? incoming.text : raw };
        const untyped = taskResult !== undefined || (incoming !== undefined && incoming.kind !== "prompt");
        // The person typed this: its read ends the cut row (`personCut`).
        if (this.assistantCut && !untyped && !blank) this.personCut = true;
        if (!untyped && !blank) this.answeredInChat(event);
        // An older page's prompt predates every live result: it sees none.
        if (!untyped && this.foldingBelow === undefined) this.seeReactions();
        // Its queued line, if the result waited, gives way to this prompt's.
        if (received) this.rows.delete(`received-${received.offerId}`);
        if (received) this.receivedOffers.add(received.offerId);
        // The steer this prompt is (its turn ended unread) keeps its place and reads as read; this record
        // opens its turn as a hidden row (`openCarriedTurn`, design S2).
        const steered = msg.steer !== true && promptId ? this.steerRows.get(promptId) : undefined;
        const keptSteer = steered !== undefined && this.rows.get(steered)?.kind === "user" ? steered : undefined;
        if (promptId && steered) {
          const kept = this.rows.get(steered);
          if (kept?.kind === "user" && kept.steer !== "landed")
            this.rows.set(steered, { ...kept, steer: "landed", version: kept.version + 1 });
          this.steerRows.delete(promptId);
          this.waitingSteers = this.waitingSteers.filter((waiting) => waiting.rowId !== steered);
        }
        // The prompt is in the transcript: a queue row of it (missed `dequeued` record, or an older listing)
        // gives way, so it never shows twice.
        if (promptId && this.queue.some((entry) => entry.id === promptId))
          this.queue = this.queue.filter((entry) => entry.id !== promptId);
        // A newer prompt means earlier steers were read; two steers can arrive in one step.
        if (msg.steer !== true) this.landSteer();
        if (msg.steer !== true && promptId) this.promptsShown.add(promptId);
        if (promptId !== undefined && promptId === this.interrupting) this.interrupting = undefined;
        // A prompt that ended the turn it went into continues that turn. Another prompt opening a turn
        // first means it never ran.
        const steer = msg.steer === true ? "waiting" : undefined;
        const continues = promptId !== undefined && this.continuations.has(promptId);
        if (continues) this.continueTurn(promptId!);
        else if (this.awaiting !== undefined && msg.steer !== true) this.dropContinuation(this.awaiting);
        const durableRowId =
          keptSteer !== undefined
            ? `carried-${keptSteer}`
            : (optimisticRowId ??
              (fallbackPromptId ? priorPromptKey(this.promptRowKeys.get(fallbackPromptId), event.seq) : undefined) ??
              `user-${event.seq}`);
        // The person's message row: the kept steer's when this record opens its turn.
        const personRowId = keptSteer ?? durableRowId;
        if (fallbackPromptId) this.promptRowKeys.set(fallbackPromptId, personRowId);
        if (incoming?.kind === "inbox")
          for (const thread of incoming.notice.threads)
            for (const id of thread.promptIds) this.inboxClaimRows.set(id, personRowId);
        // A new list, never in-place: the snapshot names rows by the list's identity.
        if (steer === "waiting") this.waitingSteers = [...this.waitingSteers, { rowId: durableRowId, promptId }];
        if (steer === "waiting" && promptId) this.steerRows.set(promptId, durableRowId);
        if (
          steer === "waiting" &&
          this.stoppingTurn &&
          (typeof msg.turnId !== "string" ||
            this.stoppingTurn.turnId === undefined ||
            msg.turnId === this.stoppingTurn.turnId)
        )
          this.lateSteers = [...this.lateSteers, durableRowId];
        const optimisticRow = optimisticRowId ? this.rows.get(optimisticRowId) : undefined;
        if (keptSteer !== undefined) {
          this.openCarriedTurn(keptSteer, typeof msg.turnId === "string" ? msg.turnId : undefined, event.at);
          if (fallbackPromptId) this.setDelivery(fallbackPromptId, { state: "read", readAt: event.at }, keptSteer);
        }
        if (keptSteer === undefined) {
          this.rows.set(durableRowId, {
            id: durableRowId,
            version: (optimisticRow?.version ?? 0) + 1,
            at: event.at,
            kind: "user",
            ...shown,
            ...(untyped ? { untyped } : {}),
            ...(sentByChief(msg) ? { from: "chief" as const } : {}),
            ...(!untyped && promptAuthor(msg) ? { author: promptAuthor(msg) } : {}),
            ...(!untyped && cliHost(msg.client) ? { viaCli: cliHost(msg.client) } : {}),
            // Origin, for the person's prompt or another agent's message alike: a harness shell's send names
            // its sender and claim too.
            ...((!untyped || incoming?.kind === "message") && promptId && this.sentFromPrompts.has(promptId)
              ? { sentFrom: this.sentFromPrompts.get(promptId) }
              : {}),
            ...(!untyped && recordedAgentText(msg.agentText) ? { agentText: recordedAgentText(msg.agentText) } : {}),
            ...(received ? { received } : {}),
            ...(steer ? { steer } : {}),
            ...(continues ? { continues } : {}),
            ...(steer === "waiting" && promptId ? { steerPromptId: promptId } : {}),
            ...(steer === "waiting" && overReply ? { steerOverReply: true as const } : {}),
            ...(promptId ? { promptId } : {}),
            ...(typeof msg.turnId === "string" ? { turnId: msg.turnId } : {}),
            // Each image keeps the bytes and size the pane's row drew, so the echo lands at the same size
            // (imageEntries.ts withSentShapes). A queued prompt has no row: its attachments are the source.
            ...(promptImages(msg.images).length > 0 && {
              images: withSentShapes(
                promptImages(msg.images),
                optimisticRow?.images ??
                  (fallbackPromptId
                    ? attachedImages(this.optimisticPromptAttachments.get(fallbackPromptId) ?? [])
                    : undefined),
              ),
            }),
            ...(inlineParts?.length ? { inlineParts } : {}),
            // Composer pastes, by position in the recorded text; only while the row shows that text as recorded
            // (a hidden harness note shifts them).
            ...(shown.text === raw &&
              pasteRanges(msg.pasted, raw).length > 0 && { pasted: pasteRanges(msg.pasted, raw) }),
            ...(fallbackPromptId && this.optimisticPromptAttachments.get(fallbackPromptId)?.length
              ? { retryAttachments: this.optimisticPromptAttachments.get(fallbackPromptId) }
              : {}),
          });
        }
        if (optimisticRowId && keptSteer === undefined) this.rows.adoptEventOrder(durableRowId);
        // A steer sits where the person sent it, not where acpmux heard it (`keepSentPlace`).
        if (steer === "waiting") this.rows.keepSentPlace(durableRowId);
        if (fallbackPromptId && keptSteer === undefined) {
          const attachments = this.optimisticPromptAttachments.get(fallbackPromptId);
          if (attachments?.length) this.retryAttachments.set(durableRowId, attachments);
          const input = this.optimisticPromptInputs.get(fallbackPromptId);
          if (input !== undefined) this.retryInputs.set(durableRowId, input);
          this.optimisticPromptInputs.delete(fallbackPromptId);
          this.optimisticPromptParts.delete(fallbackPromptId);
          this.optimisticPromptAttachments.delete(fallbackPromptId);
          // This pane's prompt reached the agent: its row (now acpmux's) shows read.
          this.setDelivery(fallbackPromptId, { state: "read", readAt: event.at }, durableRowId);
        }
        this.stoppingOpens(event);
        // A prompt opens its turn; a steer joins the open one.
        if (promptId && msg.steer !== true) this.turnPrompt = promptRoot(promptId);
        if (msg.steer !== true) this.turnCompacts = !untyped && COMPACT_PROMPT.test(raw.trimStart());
        if (msg.steer !== true)
          this.currentToolScope =
            typeof promptId === "string" && promptId ? `prompt:${promptRoot(promptId)}` : `event:${event.seq}`;
        // A turn-opening prompt is timed from its turn's own start, once that comes.
        if (!this.turnOpen) {
          this.turnStartedAtMs = undefined;
          this.turnModelHeardAtMs = undefined;
          this.turnPromptAtMs = event.at;
          this.turnOpenedSeq = event.seq;
        }
        this.turnOpen = true;
        this.turnEndSeen = false;
        if (bgDone) {
          // No prompt row: the background line opens the turn, as a `background_turn` record does.
          this.rows.delete(durableRowId);
          const named = typeof msg.turnId === "string" && msg.turnId ? msg.turnId : undefined;
          this.bgDoneTurns.set(bgDone.promptId, { failed: bgDone.failed, ...(named && { turnId: named }) });
          this.reduceBackgroundTurn(event, bgDoneStarted(bgDone));
        }
      } else if (event.kind === "stopping") {
        // acpmux took the person's Stop for the running turn (hub/cancel.rs `mark_stopping`).
        if (this.turnOpen) this.stoppingTurn = { turnId: typeof msg.turnId === "string" ? msg.turnId : undefined };
      } else if (event.kind === "turn_retrying") {
        // The harness retries the turn's failed model request (acpmux hub/turn_retry.rs): the live line says
        // the model is unreachable, never "Thinking" (Leo, 2026-11-03).
        if (this.turnOpen) this.noteRetry(event.at, readTurnRetry(msg));
      } else if (event.kind === "turn_heard") {
        // The model answered again: the retry ends (its time leaves the "Thinking" clock), and the
        // live line records the daemon-confirmed model activity.
        this.retryHeard(event.at);
        if (this.turnOpen) this.turnModelHeardAtMs = Math.max(this.turnModelHeardAtMs ?? 0, event.at);
      } else if (event.kind === "turn_alive") {
        // acpmux confirmed the model answered (including updates dropped from the transcript, such as
        // `plan` or checklist tool calls in `todo_tools.rs`): advance the silence clock so the live
        // line does not stay on "Waiting on the model's first reply".
        if (this.turnOpen && msg.progress === "modelAnswered")
          this.turnModelHeardAtMs = Math.max(this.turnModelHeardAtMs ?? 0, event.at);
      } else if (event.kind === "turn_silent") {
        // acpmux's diagnostic of a quiet model (hub/silent_turn.rs): the turn still reads Thinking.
      } else if (event.kind === "turn_started") {
        this.suggestionFenced(event.seq ?? 0);
        const startedTurnId = typeof msg.turnId === "string" && msg.turnId ? msg.turnId : undefined;
        const bgDoneStarting = typeof msg.promptId === "string" ? this.bgDoneTurns.get(msg.promptId) : undefined;
        // A carried steer opens its turn with no prompt record.
        if (msg.carried) this.promptEndsBackground(event);
        if (bgDoneStarting && startedTurnId) bgDoneStarting.turnId = startedTurnId;
        // A prompt opens its turn (user_message); one opening with none open and naming no turn is a turn
        // the agent started itself, never the previous turn's.
        const agentStarted = !this.turnOpen && startedTurnId === undefined;
        if (agentStarted) this.turnCompacts = false;
        if (!this.turnOpen) this.turnOpenedSeq = event.seq;
        this.stoppingOpens(event);
        this.stopSeesTurnOpen(event, startedTurnId, agentStarted);
        if (this.stoppingTurn && startedTurnId !== undefined && startedTurnId !== this.stoppingTurn.turnId) {
          this.stoppingTurn = undefined;
          this.lateSteers = [];
        }
        // A turn not naming its prompt has no known one, never the previous turn's.
        this.turnPrompt = typeof msg.promptId === "string" && msg.promptId ? promptRoot(msg.promptId) : undefined;
        if (startedTurnId) this.currentToolScope = `turn:${startedTurnId}`;
        else if (agentStarted) this.currentToolScope = `event:${event.seq}`;
        this.carryPrompts(msg.carried, startedTurnId, event.at);
        this.turnOpen = true;
        this.turnEndSeen = false;
        this.turnStartedAtMs = event.at;
        this.turnModelHeardAtMs = undefined;
        // A turn's claim_checks mark its own reply: until it replies, there is none to mark.
        this.lastReplyRow = undefined;
        if (startedTurnId !== undefined) this.runningTurnId = startedTurnId;
        else if (agentStarted) this.runningTurnId = undefined;
        this.turnTokens = event.seq >= this.usageFromSeq ? 0 : undefined;
        this.turnTokenSplit = this.turnTokens === undefined ? undefined : NO_TOKENS;
        this.subagents.startTurn();
        this.settleCompactions(event.seq, true);
        this.lastNamedReply = undefined;
        // A Stop before this turn never judges it.
        this.stopAnswered(event);
        this.rows.set("typing", { id: "typing", version: 1, at: event.at, kind: "typing" });
        this.rows.delete(TURN_RETRY);
      } else if (event.kind === "message_superseded") {
        const oldMessageId = typeof msg.oldMessageId === "string" ? msg.oldMessageId : undefined;
        if (oldMessageId) {
          for (const rowId of this.messageRows.get(oldMessageId) ?? []) this.supersededRowIds.add(rowId);
          applySupersededMessage(this.rows, this.messageRows, this.supersededMessageIds, oldMessageId);
          if (this.streamingAssistantMessageId === oldMessageId) {
            this.streamingAssistant = undefined;
            this.streamingAssistantMessageId = undefined;
          }
          if (this.lastNamedReply?.messageId === oldMessageId) this.lastNamedReply = undefined;
        }
      } else if (event.kind === "steer_read") {
        // The agent read this steer (acpmux `steer_end.rs`): its row is read, so it offers no X acpmux would
        // refuse. The agent's next words can come a minute later or never (tool-call-only reply); an X said
        // "Read after this step" meanwhile (Leo, 2026-11-06: "I can't ... cancel and edit these messages").
        if (typeof msg.promptId === "string") this.landSteer(msg.promptId, true);
        // What the agent writes after reading the steer answers it, below the steer: a reply held open past
        // it (`holdAssistantSegment`) ends here, even with no message id or the same one, which would run the
        // answer on above the steer (Leo, 2026-11-17: "and the message you sent after my steer... shot up.
        // instead of landing after my steer prompt"). Words before the read stay above.
        // Only the person's steer: a notice's or another agent's read leaves the same message in its row;
        // only another message starts below (`assistantCut`, cmux#65928).
        if (this.assistantCut && this.personCut) {
          this.endAssistantSegment();
          this.lastNamedReply = undefined;
          this.streamingActivity = undefined;
        }
      } else if (event.kind === "steer_withdrawn") {
        // A steer taken back before the agent read it (the X): its bubble goes and its text returned to
        // the composer.
        const id = String(msg.promptId ?? "");
        if (id && !this.withdrawnSteerIds.has(id)) {
          this.withdrawnSteerIds.add(id);
          this.withdrawnSteerVersion += 1;
        }
        const rowId = this.steerRows.get(id);
        if (rowId) {
          this.rows.delete(rowId);
          this.steerRows.delete(id);
          this.waitingSteers = this.waitingSteers.filter((waiting) => waiting.rowId !== rowId);
        }
      } else if (event.kind === "turn_error") {
        // turn_result follows with the summary; a Stop it answers settles now.
        this.stopAnswered(event);
      } else if (event.kind === "turn_end" || event.kind === "turn_result") {
        const turnStartedAtMs = this.turnStartedAtMs;
        // Only this turn's unfinished compaction needs a delayed-boundary fence; an unrelated historical
        // inferred row must not make an ordinary forced Stop a compaction Stop.
        const compactionWasRunning =
          resultTurnId !== undefined &&
          this.rows
            .compactionRows()
            .some(
              (row) =>
                row.turnId === resultTurnId &&
                (row.compaction?.state === "running" || row.compaction?.inferred === true),
            );
        // The turn's own start, read before clearing: a page starting inside the turn has its `turn_started`
        // but not its prompt, and "Worked for" still counts from the start.
        const endedTurnStartedAt = this.turnStartedAtMs;
        this.turnOpen = false;
        this.turnEndSeen = true;
        this.turnStartedAtMs = undefined;
        this.turnModelHeardAtMs = undefined;
        this.turnPromptAtMs = undefined;
        this.turnPrompt = undefined;
        this.turnCompacts = false;
        this.turnTokens = undefined;
        this.turnTokenSplit = undefined;
        this.settleCompactions(event.seq, event.kind === "turn_result" && msg.cancelForced === true);
        this.landSteer();
        // Only the daemon's turn-end event completes Stop, never a client-side deadline.
        this.stopAnswered(event);
        if (this.stoppingAfterSeq !== undefined && event.seq > this.stoppingAfterSeq) this.stoppingEnded();
        this.pendingPermission = undefined;
        this.waitingPermissions.clear();
        this.groupedPermissions.clear();
        this.openQuestions.clear();
        this.heldEdits.clear();
        // A new row, never in-place: snapshots share row objects and the transcript memo compares row
        // versions. More of the same message after the end (one the agent outran) continues in the reply's
        // row, above the end.
        this.pauseAssistantSegment();
        this.rows.delete("typing");
        this.rows.delete(TURN_RETRY);
        const checkpoint = event.kind === "turn_result" ? readSummaryCheckpoint(msg) : undefined;
        // A turn acpmux ended because its agent stopped answering (`detail` `stalled`, hub/stalled_turn.rs)
        // reads as a stop acpmux had to force: acpmux restarts the agent and goes on by itself, so no error
        // card and no paused queue (Leo, 2026-11-30, on "Paused after an error: the agent showed no sign of
        // work for 10m": "we don't need to show this message").
        const stalledEnd = event.kind === "turn_result" && msg.status === "failed" && msg.detail === "stalled";
        const status = stalledEnd ? "cancelled" : String(msg.status ?? "completed");
        const summaryId = `summary-${resultTurnId ?? event.seq}`;
        // A turn cancelled by a prompt sent now continues under that prompt; one that ended first does not.
        // Whatever ended it (acpmux cancel, agent end_turn), but not a failure, which shows.
        const continued = event.kind === "turn_result" && status !== "failed" && this.interrupting !== undefined;
        if (continued) {
          this.continuations.set(this.interrupting!, summaryId);
          this.awaiting = this.interrupting;
        }
        if (event.kind === "turn_result") this.interrupting = undefined;
        const turnId = resultTurnId;
        if (event.kind === "turn_result" && turnId) {
          if (msg.cancelForced === true && compactionWasRunning) {
            this.retiredCompactionTurnId = turnId;
            this.retiredCompactionSeq = event.seq;
          }
          this.endedTurns.add(turnId);
          if (this.runningTurnId === turnId) this.runningTurnId = undefined;
        }
        // An older acpmux's record is read by the chat's harness (tokenSplit.ts `inputIsFresh`).
        const resultTokens =
          event.kind === "turn_result"
            ? resultTokenSplit(msg, {
                harness: this.summary?.harness,
                family: this.summary?.family,
                backgroundsWork: this.summary?.backgroundsWork,
              })
            : undefined;
        // acpmux logs a named turn's `turn_end` then `turn_result`, with git stats read between
        // (hub/turns.rs `write_turn_result`). Drawing the end alone folded the work under "Worked for" a
        // frame later, after the end fold played, so the reply jumped by the fold's height. The end draws
        // the turn as its result will, under the summary the result fills in.
        const endTurnId =
          event.kind === "turn_end" && typeof msg.turnId === "string" && msg.turnId ? msg.turnId : undefined;
        if (endTurnId !== undefined && this.interrupting === undefined && !this.rows.has(`summary-${endTurnId}`)) {
          const ending = `summary-${endTurnId}`;
          this.rows.set(ending, {
            id: ending,
            version: 1,
            at: event.at,
            kind: "turnSummary",
            ...(turnStartedAtMs !== undefined && { turnStartedAtMs }),
            turnId: endTurnId,
            ...this.turnTotals(event.at, endedTurnStartedAt),
            status: msg.stopReason === "cancelled" ? "cancelled" : "completed",
          });
        }
        // The summary the turn's end drew, if any: the result takes its place and start.
        const endDrawn = event.kind === "turn_result" ? this.rows.get(summaryId) : undefined;
        const resultStartedAtMs = turnStartedAtMs ?? endDrawn?.turnStartedAtMs;
        if (event.kind === "turn_result" && Array.isArray(msg.errorChunkSeqs)) {
          const seqs = msg.errorChunkSeqs.filter(
            (seq): seq is number => typeof seq === "number" && Number.isFinite(seq),
          );
          if (seqs.length > 0) this.hideErrorChunks(seqs);
        }
        if (event.kind === "turn_result")
          this.rows.set(summaryId, {
            id: summaryId,
            version: (endDrawn?.version ?? 0) + 1,
            at: event.at,
            kind: "turnSummary",
            ...(resultStartedAtMs !== undefined && { turnStartedAtMs: resultStartedAtMs }),
            // A turn paged in from the transcript (`fetchNativeOlder`) is in no log: nothing forks or edits
            // through it (acpmux forks only through a logged record, `fork_through.rs`).
            ...(event.seq >= 1 ? { seq: event.seq } : {}),
            ...(turnId ? { turnId } : {}),
            ...this.turnTotals(event.at, endedTurnStartedAt),
            ...(event.kind === "turn_result" && resultTokens ? { tokens: resultTokens } : {}),
            status,
            ...(continued ? { continued } : {}),
            // An agent that could not start ends its turn with `error` and no `errorText` (acpmux
            // fail_unstarted_turn): the row still names it, as the paused queue's note does.
            error: stalledEnd
              ? undefined
              : (msg.errorText ?? (status === "failed" && typeof msg.error === "string" ? msg.error : undefined)),
            ...(typeof msg.errorCode === "string" && msg.errorCode ? { errorCode: msg.errorCode } : {}),
            ...(typeof msg.harness === "string" && msg.harness.trim() ? { harness: msg.harness.trim() } : {}),
            ...(checkpoint ? { checkpoint } : {}),
            // acpmux ended a turn whose agent ignored Stop (`hub/cancel.rs`). It reads as any stop; only the
            // footer tooltip says cmux ended it (Leo, 2026-11-03: "idk if it should be showing things like that").
            ...(msg.cancelForced === true || stalledEnd ? { stopForced: true as const } : {}),
            // Who or what stopped it (hub/stop_cause.rs); a stall is acpmux's own stop.
            ...(typeof msg.stopCause === "string" && msg.stopCause
              ? { stopCause: msg.stopCause }
              : stalledEnd
                ? { stopCause: "stalled" }
                : {}),
          });
        if (event.kind === "turn_result") this.deferLateSteers(turnId, status);
        this.streamingAssistant = undefined;
        this.streamingAssistantMessageId = undefined;
        this.lastNamedReply = undefined;
        this.streamingActivity = undefined;
        // A background finish's turn ends, summary included: success is quiet, its line alone (the agent's
        // acknowledgement draws nothing); a failure keeps its line over the agent's reply, which says why
        // (conversation/bgDoneNotice.ts). The result names its prompt, or only its turn.
        const resultTurn = typeof msg.turnId === "string" && msg.turnId ? msg.turnId : undefined;
        const bgDoneId =
          typeof msg.promptId === "string" && this.bgDoneTurns.has(msg.promptId)
            ? msg.promptId
            : resultTurn === undefined
              ? undefined
              : [...this.bgDoneTurns].find(([, turn]) => turn.turnId === resultTurn)?.[0];
        const bgDoneTurn = bgDoneId === undefined ? undefined : this.bgDoneTurns.get(bgDoneId);
        if (event.kind === "turn_result" && bgDoneId && bgDoneTurn) this.endBgDoneTurn(event, bgDoneId, "result");
      } else if (event.kind === "queue_declined") {
        // The owner declined a guest's prompt: one quiet line where declined, never silent.
        this.declinedRow(event);
        this.reduceLiveState(event);
      } else if (!reduceAgentPair(this.rows, event)) this.reduceLiveState(event);
      return;
    }
    if (!update) return;
    const commands = commandsFromUpdate(update);
    if (commands) {
      this.commands = commands;
      this.commandsApplied = true;
      if (this.selectedSessionId) rememberCommands(this.selectedSessionId, commands);
      return;
    }
    const text = textFromContent(update.content);
    const phase = update._meta?.codex?.phase;
    const assistantPhase = phase === "commentary" || phase === "final_answer" ? phase : undefined;
    if (event.kind === "agent_message_chunk" && (text || assistantPhase)) {
      if (event.seq >= 1 && this.suppressedErrorChunkSeqs.has(event.seq)) return;
      const messageId =
        typeof update.messageId === "string" && update.messageId.length > 0 ? update.messageId : undefined;
      if (messageId && this.supersededMessageIds.has(messageId)) return;
      const priorRows = messageId ? this.messageRows.get(messageId) : undefined;
      if (!text && assistantPhase && priorRows?.length) {
        for (const rowId of priorRows) {
          const prior = this.rows.get(rowId);
          if (!prior) continue;
          if (prior.assistantPhase !== assistantPhase)
            this.rows.set(rowId, { ...prior, assistantPhase, version: prior.version + 1 });
          // Codex stamps a message's phase twice: once on `item/started`, before its first delta,
          // and again on `item/completed`, when its text is whole (its deltas carry no phase,
          // codex_app_server/message_phases.rs). The echo of a phase the row already has is that
          // completion: `textComplete`, which is what the ask inside a final answer waits for
          // (turns.ts `answerComplete`). The row keeps streaming until its turn ends, so what it
          // draws (`keepsReplyRoom`, the tail's safe boundary) is unchanged here.
          else if (prior.textComplete !== true)
            this.rows.set(rowId, { ...prior, textComplete: true, version: prior.version + 1 });
        }
        return;
      }
      if (text) {
        acpmuxPerf.markAgent("firstToken");
        acpmuxPerf.markToken();
        actionTrace.firstToken(event.at);
      }
      // Subagents spawned after the session's own text form a new group.
      this.subagents.closeBatch();
      if (messageId && this.streamingAssistantMessageId && messageId !== this.streamingAssistantMessageId) {
        const prior = this.streamingAssistant ? this.rows.get(this.streamingAssistant) : undefined;
        if (prior) this.rows.set(prior.id, { ...prior, version: prior.version + 1, streaming: false });
        this.streamingAssistant = undefined;
        this.streamingAssistantMessageId = undefined;
      }
      // A message whose row ended at no agent step (`pausedReply`) — or was interrupted mid-stream
      // by an interleaved tool call / permission (`lastNamedReply`) — continues in that same row:
      // one `messageId` stays one Markdown bubble (never sliced mid-word across an open span).
      const paused = this.pausedReply;
      let resumedAfterActivity = false;
      if (!this.streamingAssistant && paused && messageId === paused.messageId && this.rows.has(paused.row)) {
        this.streamingAssistant = paused.row;
        this.streamingAssistantMessageId = messageId;
        this.assistantCut = false;
        this.personCut = false;
      } else if (
        !this.streamingAssistant &&
        messageId &&
        this.lastNamedReply &&
        messageId === this.lastNamedReply.messageId &&
        this.rows.has(this.lastNamedReply.row)
      ) {
        this.streamingAssistant = this.lastNamedReply.row;
        this.streamingAssistantMessageId = messageId;
        this.assistantCut = false;
        this.personCut = false;
        resumedAfterActivity = this.lastNamedReply.cutByActivity === true;
      }
      this.pausedReply = undefined;
      // After a cut only the cut message's own text goes on in its row; anything else starts below.
      if (this.assistantCut && messageId !== this.streamingAssistantMessageId) this.endAssistantSegment();
      // acpmux ends a reply's segment where the pane cuts its row (hub/stream.rs `cuts_reply`): a chunk of
      // another segment starts its own row when chunks carry no messageId (or a different messageId), so a
      // page lacking the cut's record still draws two rows. Under the same messageId, chunks always stay in
      // one row — even if an older recorded log bumped the segment number across an interleaved tool call.
      const stampedSegment = replySegment(event);
      const stamped = stampedSegment === undefined ? undefined : replyRowKey(stampedSegment, messageId);
      const segment = this.streamingSegment;
      if (
        stamped !== undefined &&
        this.streamingAssistant &&
        segment?.row === this.streamingAssistant &&
        segment.segment !== stamped &&
        (!messageId || messageId !== this.streamingAssistantMessageId)
      ) {
        const prior = this.rows.get(this.streamingAssistant);
        if (prior) this.rows.set(prior.id, { ...prior, version: prior.version + 1, streaming: false });
        this.streamingAssistant = undefined;
        this.streamingAssistantMessageId = undefined;
      }
      const sameMessage = Boolean(
        this.streamingAssistant &&
        (!messageId || !this.streamingAssistantMessageId || this.streamingAssistantMessageId === messageId),
      );
      if (!sameMessage) {
        this.assistantCut = false;
        this.personCut = false;
      }
      // A reply's row is named by the segment acpmux stamped on its chunks (`_meta.acpmux.segment`,
      // hub/stream.rs), identical from any page start, so a page-cut reply keeps its row (and node) when the
      // older page arrives. Older logs have none: the first chunk read names it.
      const id = sameMessage
        ? this.streamingAssistant!
        : stamped !== undefined && !this.rows.has(`assistant-${stamped}`)
          ? `assistant-${stamped}`
          : `assistant-${event.seq}`;
      // An older page's chunks of a held reply: their row joins the held one once the page folded.
      if (!sameMessage && stamped !== undefined && id !== `assistant-${stamped}` && this.foldingBelow !== undefined) {
        const into = `assistant-${stamped}`;
        if (this.rows.get(into)?.kind === "assistant" && this.rows.orderOf(into) >= this.foldingBelow)
          this.stampedJoins.set(id, into);
      }
      // A chunk the row already took (seq at or below its newest) adds nothing.
      const taken = this.replyChunkSeq.get(id);
      if (taken !== undefined && event.seq <= taken) return;
      this.replyChunkSeq.set(id, event.seq);
      if (text) {
        const chunks = this.replyChunks.get(id) ?? [];
        chunks.push({ seq: event.seq, text });
        this.replyChunks.set(id, chunks);
        if (event.seq >= 1) this.chunkSeqRow.set(event.seq, id);
      }
      this.streamGrew = sameMessage;
      // A message after the reply streaming when the steer went: the agent read it.
      if (!sameMessage) this.landSteer();
      const existing = this.rows.get(id);
      const messageTurnStartedAtMs = existing?.turnStartedAtMs ?? this.turnStartedAtMs;
      // Text after tool calls is a new segment; the next tool call opens a new fold.
      this.streamingActivity = undefined;
      this.rows.set(id, {
        id,
        version: (existing?.version ?? 0) + 1,
        at: existing?.at ?? event.at,
        kind: "assistant",
        ...(messageTurnStartedAtMs !== undefined && { turnStartedAtMs: messageTurnStartedAtMs }),
        ...(existing?.modelCalls && { modelCalls: existing.modelCalls }),
        text: `${existing?.text ?? ""}${text}`,
        ...((assistantPhase ?? existing?.assistantPhase) && {
          assistantPhase: assistantPhase ?? existing?.assistantPhase,
        }),
        // A chunk carrying phase with its text is a whole message, not a delta (a watched Codex rollout's
        // reply, a replayed history message).
        ...(((text && assistantPhase) || existing?.textComplete === true) && { textComplete: true }),
        streaming: true,
      });
      if (resumedAfterActivity) this.rows.placeAfterCurrent(id);
      this.streamingAssistant = id;
      this.lastReplyRow = id;
      this.streamingAssistantMessageId = messageId;
      this.lastNamedReply = messageId ? { row: id, messageId } : undefined;
      if (stamped !== undefined) this.streamingSegment = { row: id, segment: stamped };
      else if (!sameMessage) this.streamingSegment = undefined;
      if (messageId) {
        const ids = this.messageRows.get(messageId) ?? [];
        if (!ids.includes(id)) this.messageRows.set(messageId, [...ids, id]);
      }
      this.rows.delete("typing");
    } else if (event.kind === "hook_run") {
      // A hook's run that said something (acpmux claude_stdio hook_runs.rs): one row the Verbose
      // level draws, folded (conversation/hookRun.ts). It ends no reply or tool group, so the
      // levels that hide it group the turn as before.
      const hookRun = hookRunOf(update);
      if (!hookRun) return;
      const id = `hook-run-${event.seq}`;
      this.rows.set(id, { id, version: 1, at: event.at, kind: HOOK_RUN, hookRun });
    } else if (event.kind === "stop_hook_feedback") {
      // A Stop hook blocked the agent's stop and sent it back with a reason (acpmux claude_stdio): one quiet
      // notice line from "hook" in the running turn, reason behind its chevron, so the agent's next words
      // read as the hook's doing. Leo, 2026-11-22: "i assume you got re-prompted here. i thought we removed
      // those. you also basically said the same thing, so there didnt seem to be a point to that. if you
      // did get hooked, i think it should get displayed better."
      this.endAssistantSegment();
      this.lastNamedReply = undefined;
      this.streamingActivity = undefined;
      const reason = typeof update?.text === "string" ? update.text : "";
      const raw = `Stop hook feedback:\n${reason}`;
      const read = automatedNotice(raw);
      if (!read) return;
      const message = {
        name: read.notice.sender,
        notice: read.notice,
        text: shownNoticeBody(read.notice, read.body),
        raw,
      };
      const id = `stop-hook-${event.seq}`;
      this.rows.set(id, {
        id,
        version: 1,
        at: event.at,
        kind: "user",
        text: noticeRowText(read.notice, message.text),
        incoming: { kind: "message", message },
        untyped: true,
        continues: true,
      });
    } else if (event.kind === "agent_thought_chunk" && text) {
      const steers = this.waitingSteers.length;
      this.landSteer();
      this.endAssistantSegment();
      if (this.lastNamedReply) this.lastNamedReply = { ...this.lastNamedReply, cutByActivity: true };
      const id = this.streamingActivity ?? `activity-${event.seq}`;
      const existing = this.rows.get(id);
      const last = existing?.items?.at(-1);
      this.streamGrew = steers === 0 && last?.kind === "thought" && !last.tool;
      this.rows.set(id, {
        id,
        version: (existing?.version ?? 0) + 1,
        at: existing?.at ?? event.at,
        kind: "activity",
        toolCount: existing?.toolCount ?? 0,
        items: appendThought(existing?.items ?? [], text, event.at),
        streaming: true,
        ...(existing?.modelCalls && { modelCalls: existing.modelCalls }),
      });
      this.streamingActivity = id;
    } else if (event.kind === "tool_call" || event.kind === "tool_call_update") {
      const callId = String(update.toolCallId ?? `tool-${event.seq}`);
      const tool = update._meta?.claude?.tool ?? update.title;
      // A call starting under a seen id is a new call (adapters may number per run): hidden only if it is
      // itself one of the calls below.
      if (event.kind === "tool_call") this.planCalls.delete(callId);
      // A harness's to-do tool (Claude's TodoWrite, Muse's write_todos, DeepSeek's todo_write) draws
      // nothing: cmux keeps no to-do list, and old chats still hold such calls (hiddenTools.ts).
      if (event.kind === "tool_call" && (isTodoToolCall(update, tool) || isMuseTodoCall(update)))
        this.planCalls.add(callId);
      // A Codex `sleep` ("Wait 45000 ms") draws nothing (hiddenTools.ts `isCodexSleep`).
      if (event.kind === "tool_call" && isCodexSleep(update)) this.planCalls.add(callId);
      if (this.planCalls.has(callId)) return;
      // An update to a shown call stays in its fold; a new visible call ends the text segment. Discovery
      // plumbing gets an activity row for pending/failed, but a completed one is filtered and must not split
      // a message. A new call under a carried id is another call (cx-jzhka); an update finds its running call.
      if (event.kind === "tool_call" && this.foldingBelow === undefined) this.openCalls.delete(callId);
      const known =
        this.toolRows.get(callId) ??
        (event.kind === "tool_call_update" && this.foldingBelow === undefined ? this.openCalls.get(callId) : undefined);
      const knownRow = known && this.rows.has(known) ? known : undefined;
      // A result for a call this page never saw, naming nothing (a hidden call's, hiddenTools.ts). A terminal
      // result can arrive on its own page before the opener: keep it in a temporary row so the opener page
      // can reconcile it, else the call stays in progress (review F1).
      const terminal = ["completed", "failed", "stopped"].includes(String(update.status));
      const carriesResult =
        update.content !== undefined || update.rawOutput !== undefined || (terminal && update.error);
      const callUnseen = !knownRow && event.kind === "tool_call_update" && showsNothing(update);
      if (callUnseen && !carriesResult) return;
      // That held result draws and counts as nothing (`awaitingCall`, hiddenTools.ts) until its call's page
      // joins it, as a hidden call's result does: no row, no cut in the reply.
      if (!knownRow && !callUnseen && !isPlumbingCall(update)) {
        this.endAssistantSegment();
        if (this.lastNamedReply) this.lastNamedReply = { ...this.lastNamedReply, cutByActivity: true };
      }
      const id = knownRow ?? this.streamingActivity ?? `activity-${event.seq}`;
      const existing = this.rows.get(id);
      const items = [...(existing?.items ?? [])];
      const itemIndex = items.findIndex((item) => item.tool?.id === callId);
      const previous = itemIndex >= 0 ? items[itemIndex] : undefined;
      const merged = this.holdEdit(
        mergeToolItem(previous, withRecipient(update, event.msg.params), callId, text, event.at),
        itemIndex < 0 || items[itemIndex].tool?.status === "pending",
      );
      if (
        previous?.tool?.background &&
        !previous.tool.command &&
        merged.tool?.command &&
        !callDescription(update.rawInput)
      )
        merged.tool.description = backgroundCallLabel(previous.tool, merged.tool.command);
      const awaiting =
        itemIndex < 0 ? callUnseen : items[itemIndex].tool?.awaitingCall === true && showsNothing(update);
      const awaited: AcpmuxActivity =
        merged.tool && (merged.tool.awaitingCall === true) !== awaiting
          ? { ...merged, tool: withAwaitingCall(merged.tool, awaiting) }
          : merged;
      // The opening record a shed held aside for a call whose oldest output went (`keepSplits`): its fold is cut.
      const item: AcpmuxActivity =
        awaited.tool && !awaited.tool.earlierOutput && this.earlierOutputOpeners.has(event)
          ? { ...awaited, tool: { ...awaited.tool, earlierOutput: true } }
          : awaited;
      const priorTool = itemIndex >= 0 ? items[itemIndex].tool : undefined;
      // Streaming output alone leaves the summary unchanged.
      const summaryChanged = (
        ["title", "description", "command", "inputSummary", "kind", "status", "exitCode", "startedAt"] as const
      ).some((key) => priorTool?.[key] !== item.tool?.[key]);
      if (itemIndex >= 0) items[itemIndex] = item;
      else items.push(item);
      const row: AcpmuxRow = {
        id,
        version: (existing?.version ?? 0) + 1,
        at: existing?.at ?? event.at,
        kind: "activity",
        toolCount: items.filter((entry) => entry.kind === "tool" && !isCompletedPlumbingTool(entry.tool)).length,
        items,
        streaming: item.tool?.status !== "completed" && item.tool?.status !== "failed",
        ...(existing?.modelCalls && { modelCalls: existing.modelCalls }),
      };
      this.rows.set(id, row, itemIndex < 0 || !row.streaming || summaryChanged);
      this.toolRows.set(callId, id);
      if (this.foldingBelow === undefined && (!row.streaming || item.tool?.status === "stopped"))
        this.openCalls.delete(callId);
      // A call folded before any prompt or turn start of its page (an older page cut mid-turn) has no known scope: paging reconciliation may join it to that call's row in any turn.
      if (!this.toolRowScopes.has(id) && this.currentToolScope !== undefined)
        this.toolRowScopes.set(id, this.currentToolScope);
      if (!knownRow) this.streamingActivity = id;
    } else if (event.kind === "background_task_update") {
      const task = backgroundTask(update, event.at);
      if (!task) return;
      // The shell's state goes on the call that started it, so its "Ran" row turns from running to finished in place, in any turn (Leo 2026-10-20: never a second row).
      if (this.markBackgroundCall(task, event.at)) return;
      // Without its call (on a page not loaded) only how it ended is noted.
      if (task.state === "running") return;
      // Noted where it ended, closing the tool fold as a tool call would. A streaming message stays open so the note never splits its text (Leo, 2026-11-03: "this chat's text stream got cut in the
      // middle by a tool call which is weird").
      if (!this.streamingAssistant) this.endAssistantSegment();
      this.streamingActivity = undefined;
      const id = `bgtask-${event.seq}`;
      const source = this.backgroundSources.get(task.toolCallId);
      this.rows.set(id, {
        id,
        version: 1,
        at: event.at,
        kind: "backgroundTask",
        backgroundTask: {
          ...task,
          command: task.command || source?.command || "",
          description:
            source?.description === null
              ? undefined
              : task.description || source?.description || backgroundNoticeLabel(task),
          state: task.state,
        },
      });
    } else if (event.kind === "compaction") {
      const read = compactionOf(update);
      if (!read) return;
      // The cache timer's compaction says why it ran; a wrapper's own reason stays.
      const compaction =
        this.cacheCompactPrompt && read.reason === undefined ? { ...read, reason: CACHE_EXPIRY_REASON } : read;
      // A cancelled compaction's boundary may arrive after the next prompt starts another, and running updates carry no identity, so neither can lift this fence. Unscoped boundaries must not claim completion; the turn's terminal result settles any running row with the inferred outcome.
      if (this.compactionFenceSeq !== undefined && compaction.state !== "running") return;
      // A finished compaction replaced the context, so its prompt cache is gone until the next call writes one (acpmux sends that expiry); the card stops counting down.
      if (compaction.state === "completed" && this.usage?.cacheExpiresAt !== undefined) {
        const { cacheExpiresAt: _gone, ...rest } = this.usage;
        this.usage = rest;
      }
      // A note between messages: the text and tool fold before it close.
      this.endAssistantSegment();
      this.streamingActivity = undefined;
      // One row per compaction: its end replaces the latest running note, or the latest one its turn's end noted as failed (a forced Stop the compaction outlived). Claude Code re-announces compacting every 30 seconds, so a running note joins the latest running one, or the latest the next turn's start noted as failed; else it starts a row. An older history page binds to its own rows, never a live one.
      let running: AcpmuxRow | undefined;
      for (const row of this.rows.compactionRows())
        if (
          row.kind === "compaction" &&
          (row.compaction?.state === "running" ||
            (row.compaction?.inferred === true &&
              (compaction.state !== "running" ||
                event.at - (this.compactionHeardAt.get(row.id) ?? -Infinity) <= COMPACTION_REPEAT_WINDOW))) &&
          (compaction.state !== "running" ||
            row.turnId === undefined ||
            this.runningTurnId === undefined ||
            row.turnId === this.runningTurnId) &&
          (row.seq ?? 0) < event.seq &&
          (row.seq ?? 0) > (running?.seq ?? -1) &&
          (this.compactionFenceSeq === undefined || (row.seq ?? 0) >= this.compactionFenceSeq)
        )
          running = row;
      const id = running?.id ?? `compaction-${event.seq}`;
      const compactionTurnId = compaction.state === "running" ? this.runningTurnId : running?.turnId;
      if (compaction.state === "running") this.compactionHeardAt.set(id, event.at);
      else this.compactionHeardAt.delete(id);
      this.rows.set(id, {
        id,
        version: (running?.version ?? 0) + 1,
        at: running?.at ?? event.at,
        seq: running?.seq ?? event.seq,
        kind: "compaction",
        // Local attribution comes only from the daemon's real running turn id; the unscoped source boundary is never promoted to terminal-turn authority.
        ...(compactionTurnId ? { turnId: compactionTurnId } : {}),
        compaction:
          compaction.state === "running" && running?.compaction
            ? stillRunning(running.compaction, compaction)
            : compaction,
      });
      // A compaction that went on into the next turn belongs there, as its live line under what the turn holds, never back in the earlier turn (Leo, 2026-11-09: "im still seeing compacting not be at the bottom").
      if (
        compaction.state === "running" &&
        running &&
        this.runningTurnId !== undefined &&
        running.turnId !== this.runningTurnId
      )
        this.rows.placeAfterCurrent(id);
      // A compaction the person steered into while it ran ends where its live line stood, under
      // that steer: the note never lands over the steer and pushes it down (Leo, 2026-11-25: "the
      // animation for compaction and a message sent/steered during compaction is weird ... layout
      // shifts and awkward looking animations"). One look over the rows since it started (a few).
      // A late result updates an inferred note in place, even if another steer has since arrived.
      else if (
        compaction.state !== "running" &&
        running?.compaction?.state === "running" &&
        this.ownSteerBelow(running.id)
      )
        this.rows.placeAfterCurrent(id);
    }
  }

  /// Whether the person's own steer sorts after compaction row `id` (steered while it ran). Looks over the few rows since it. False once `settleCompactions` already moved it under the steer, so it moves at most once.
  private ownSteerBelow(id: string): boolean {
    return this.rows.rowsFrom(this.rows.orderOf(id)).some(sentByPerson);
  }

  /// Puts a background shell's update on the call that started it; returns whether it found the call. The row's version moves, so it redraws wherever it is, even in an ended turn (conversation/turns.ts reshapes the turn). A shell ends once: a late `running` leaves an ended one alone.
  /// `mergedFrom`: the held record whose row an older page's call takes this end from (`OrderedRows.mergeChanges`).
  private markBackgroundCall(task: BackgroundUpdate, at: number, mergedFrom?: number): boolean {
    const found = this.backgroundCall(task);
    if (!found) return false;
    const [row, index] = found;
    const items = [...(row.items ?? [])];
    const item = items[index]!;
    const tool = item.tool!;
    const ended = task.state !== "running";
    if (!ended && tool.background && tool.background.state !== "running") return true;
    const background: AcpmuxBackgroundState = {
      state: task.state,
      ...(task.reason ? { reason: task.reason } : {}),
      ...(task.exitCode !== undefined ? { exitCode: task.exitCode } : {}),
      ...(ended ? { endedAt: at } : {}),
    };
    const command = tool.command || task.command;
    const inferred = !task.command && task.description === command?.trim() ? undefined : task.description;
    const description = backgroundCallLabel(tool, command, inferred);
    items[index] = {
      ...item,
      tool: { ...tool, description, background },
    };
    this.rows.set(row.id, { ...row, version: row.version + 1, items }, true);
    if (mergedFrom !== undefined) this.rows.mergeChanges(row.id, row.id, mergedFrom);
    return true;
  }

  /// The call a background shell's update is about: the newest call with its tool call id (an adapter that numbers per process reuses ids, cx-jzhka). Without an id, the newest shell call running the same command that has not ended in the background.
  private backgroundCall(task: BackgroundUpdate): [AcpmuxRow, number] | undefined {
    let found: [AcpmuxRow, number] | undefined;
    for (const row of this.rows.values()) {
      if (row.kind !== "activity") continue;
      (row.items ?? []).forEach((item, index) => {
        const tool = item.tool;
        if (!tool) return;
        const same = task.toolCallId
          ? tool.id === task.toolCallId
          : tool.kind === "execute" &&
            !!task.command &&
            tool.command === task.command &&
            (tool.background?.state ?? "running") === "running";
        if (same) found = [row, index];
      });
    }
    return found;
  }

  /// A call that asks before running stays "pending" until it completes or fails: Claude sends a proposed edit, diff included, before asking, and it is not yet an edit.
  private markAwaitingPermission(callId: unknown): void {
    if (callId != null) this.heldEdits.add(String(callId));
    const id = callId == null ? undefined : this.toolRows.get(String(callId));
    const row = id ? this.rows.get(id) : undefined;
    if (!row) return;
    const items = (row.items ?? []).map((item) =>
      item.tool?.id === String(callId) && item.tool.status === "in_progress"
        ? { ...item, tool: { ...item.tool, status: "pending" } }
        : item,
    );
    this.rows.set(row.id, { ...row, version: row.version + 1, items });
  }

  /// `item` as the transcript shows it: an edit awaiting a permission question stays "pending". Claude asks one question at a time, so an edit arriving while another's question is open sends its diff first and waits too. `isNew`: the call had not run yet (acpmux names a call as its block starts, pending; its input and diff come in its update).
  private holdEdit(item: AcpmuxActivity, isNew: boolean): AcpmuxActivity {
    const tool = item.tool;
    if (!tool) return item;
    if (tool.status === "completed" || tool.status === "failed") {
      this.heldEdits.delete(tool.id);
      return item;
    }
    const isEdit = tool.kind === "edit" || tool.kind === "fileChange";
    if (isNew && isEdit && this.openQuestions.size > 0) this.heldEdits.add(tool.id);
    if (!this.heldEdits.has(tool.id) || tool.status === "pending") return item;
    return { ...item, tool: { ...tool, status: "pending" } };
  }

  /// The tool calls and time since the turn's user message. A prompt still sending (queued behind this turn) or failed did not start a turn. With no prompt held (a page starting inside the turn), time runs from `turn_started` (`startedAt`); with neither it is unknown, never the time since the first held row.
  private turnTotals(endedAt: number, startedAt?: number): { durationMs?: number; toolCount: number } {
    // An older page's turn ends below the held rows: its prompt is the last one before them.
    const below = this.foldingBelow;
    // A folding older page (`OrderedRows.beginPrepend`): walk back over the rows it made, the only rows ordered before `below`, in record order, without merging them into the held order at every turn's end.
    const made = below !== undefined ? this.rows.prependedRows() : undefined;
    if (made) {
      let user: AcpmuxRow | undefined;
      let toolCount = 0;
      // A row dropped and remade under its id is listed twice: count it once.
      const seen = new Set<string>();
      for (let at = made.length; at > 0;) {
        const id = made[(at -= 1)]!;
        if (seen.has(id)) continue;
        seen.add(id);
        const row = this.rows.get(id);
        if (!row || row.pending || row.failed) continue;
        if (opensTurn(row)) {
          user = row;
          break;
        }
        if (row.kind === "activity") toolCount += row.toolCount ?? 0;
      }
      const from = user?.at ?? startedAt;
      return { durationMs: from === undefined ? undefined : Math.max(0, endedAt - from), toolCount };
    }
    // Walk back from the newest row (or newest above `below`) to the turn's prompt: O(turn), not a copy and sort of every held row at each turn's end.
    const rows = this.rows.inOrder();
    let at = rows.length;
    if (below !== undefined) {
      let low = 0;
      // ends: binary search: each pass halves at - low
      while (low < at) {
        const middle = (low + at) >>> 1;
        if (this.rows.orderOf(rows[middle]!.id) < below) low = middle + 1;
        else at = middle;
      }
    }
    // A steer continues its turn: time and calls run from the prompt that opened it.
    let user: AcpmuxRow | undefined;
    let toolCount = 0;
    // ends: `at` falls by one each pass, to 0 at most
    while (at > 0) {
      const row = rows[(at -= 1)]!;
      if (row.pending || row.failed || (below !== undefined && this.rows.orderOf(row.id) >= below)) continue;
      if (opensTurn(row)) {
        user = row;
        break;
      }
      if (row.kind === "activity") toolCount += row.toolCount ?? 0;
    }
    const from = user?.at ?? startedAt;
    return { durationMs: from === undefined ? undefined : Math.max(0, endedAt - from), toolCount };
  }

  /// A turn the held page started inside ends with unknown time and only the held calls (`turnTotals`). Once an older page brings its prompt, time and calls cover the whole turn, counted as `turnTotals` does. A summary with a time keeps it; unchanged numbers get no new version.
  /// `below`: the first held row's place before the page folded. Only the first held turn ending at or after it can change, so the walk stops there and a page costs its own rows.
  private timeTurnsOpenedAbove(below: number): void {
    let from: number | undefined;
    let calls = 0;
    for (const row of this.rows.inOrder()) {
      if (row.pending || row.failed) continue;
      const order = this.rows.orderOf(row.id);
      if (from === undefined && order >= below) return;
      const pastHeld = row.kind === "turnSummary" && order >= below;
      if (opensTurn(row)) {
        if (order >= below) return;
        from = row.at;
        calls = 0;
      } else if (row.kind === "activity") {
        calls += row.toolCount ?? 0;
      } else if (row.kind === "turnSummary") {
        if (from !== undefined) {
          const durationMs = row.durationMs ?? Math.max(0, row.at - from);
          if (durationMs !== row.durationMs || calls !== row.toolCount)
            this.rows.set(row.id, { ...row, version: row.version + 1, durationMs, toolCount: calls });
        }
        if (pastHeld) return;
        from = undefined;
        calls = 0;
      }
    }
  }

  /// The prompt sent now `promptId` ran: the turn it ended goes on under it.
  private continueTurn(promptId: string): void {
    if (this.awaiting === promptId) this.awaiting = undefined;
  }

  /// The prompt sent now `promptId` will not run (removed, refused, its turn failed, or another ran first): the turn it ended reads as ended (Stop's "You stopped after", footer, checkpoint). Only on a record that says so: between `dequeued` and its own record the chat reads idle while the prompt is about to run.
  private dropContinuation(promptId: string): void {
    const id = this.continuations.get(promptId);
    const summary = id ? this.rows.get(id) : undefined;
    if (summary?.continued)
      this.rows.set(summary.id, { ...summary, continued: undefined, version: summary.version + 1 });
    this.continuations.delete(promptId);
    if (this.awaiting === promptId) this.awaiting = undefined;
  }

  /// The rows of the waiting steers (snapshot `waitingSteers`), one array while the list holds.
  private steerRowIds(): readonly string[] {
    if (this.waitingSteerRows?.from !== this.waitingSteers)
      this.waitingSteerRows = {
        from: this.waitingSteers,
        rows: this.waitingSteers.map((waiting) => waiting.rowId),
      };
    return this.waitingSteerRows.rows;
  }

  /// The row of the person's newest unread steer (not another session's message): it carries Send now while several wait. Send now stops the step and the agent then reads every waiting steer, so one covers all (Leo,
  /// 2026-11-01: "why are ALL of these send now???? aren't these steers???").
  private newestOwnSteer(): string | undefined {
    for (let i = this.waitingSteers.length - 1; i >= 0; i--) {
      const row = this.rows.get(this.waitingSteers[i]!.rowId);
      if (row && row.kind === "user" && !row.incoming && !row.inboxThread && row.steerPromptId) return row.id;
    }
    return undefined;
  }

  /// A stopped turn's end: each steer logged after its `stopping` record goes below the stop line as a plain message, since the agent never read it. Any other end leaves them as landed.
  private deferLateSteers(turnId: string | undefined, status: string): void {
    const stopping = this.stoppingTurn;
    if (!stopping) return;
    if (turnId !== undefined && stopping.turnId !== undefined && turnId !== stopping.turnId) return;
    const late = this.lateSteers;
    this.stoppingTurn = undefined;
    this.lateSteers = [];
    if (status !== "cancelled" && status !== "interrupted") return;
    for (const rowId of late) {
      const row = this.rows.get(rowId);
      if (row?.kind !== "user") continue;
      // Queued again already: its queued card draws it at the chat's end.
      if (row.promptId !== undefined && this.queue.some((entry) => entry.id === row.promptId)) {
        this.rows.delete(rowId);
        continue;
      }
      const { steer: _steer, steerPromptId: _steerPromptId, ...rest } = row;
      this.rows.set(rowId, { ...rest, version: row.version + 1, afterStop: true });
      this.rows.placeAfterCurrent(rowId);
    }
  }

  /// A prompt acpmux queued again: a steer drawn below a stop gives way to its queued card.
  private dropDeferredSteer(promptId: string, text: string): void {
    for (const row of this.rows.values())
      if (
        row.kind === "user" &&
        row.afterStop === true &&
        // Match by promptId when present, by text only when absent, so same-text messages with different prompts never both go.
        (row.promptId !== undefined ? row.promptId === promptId : (row.resend ?? row.text) === text)
      )
        this.rows.delete(row.id);
  }

  /// The prompts a turn ended without reading, which acpmux carried into this new turn (`turn_started.carried.promptIds`). A steer sent into the earlier turn keeps its place: its place is its send, never its read (hq docs/design/transcript-steer-and-fold-order.md S2); the ended turn draws prompt, Worked for, steer, reply (S8, conversation/turns.ts `lateSteersLast`). It reads as read now, and a hidden row opens the carried turn (`openCarriedTurn`). Moving it to this turn's start jumped it under the reply it was sent during (Leo, 2026-11-29: the ordering broke entirely). A carried prompt with no steer row moves as before.
  private carryPrompts(carried: unknown, turnId: string | undefined, at: number): void {
    const ids = (carried as { promptIds?: unknown } | undefined)?.promptIds;
    if (!Array.isArray(ids)) return;
    let opener: string | undefined;
    for (const id of ids) {
      if (typeof id !== "string") continue;
      const rowId = this.steerRows.get(id) ?? this.promptRowKeys.get(id);
      const row = rowId ? this.rows.get(rowId) : undefined;
      if (!rowId || !row || row.kind !== "user") continue;
      this.steerRows.delete(id);
      this.waitingSteers = this.waitingSteers.filter((waiting) => waiting.rowId !== rowId);
      this.lateSteers = this.lateSteers.filter((late) => late !== rowId);
      if (row.steer !== undefined) {
        if (row.steer !== "landed") this.rows.set(rowId, { ...row, steer: "landed", version: row.version + 1 });
        opener ??= rowId;
        continue;
      }
      const { steer: _steer, steerPromptId: _steerPromptId, ...rest } = row;
      this.rows.set(rowId, {
        ...rest,
        version: row.version + 1,
        ...(turnId !== undefined ? { turnId } : {}),
      });
      this.rows.adoptEventOrder(rowId);
    }
    if (opener !== undefined) this.openCarriedTurn(opener, turnId, at);
  }

  /// The hidden prompt row opening a turn that carries the person's steer `person`, which keeps its place in the earlier turn (`carryPrompts`): the carried turn draws as its own, under the ended one's footer, with no second copy of the message. Never a silent turn (silentTurns.ts): it answers the person.
  private openCarriedTurn(person: string, turnId: string | undefined, at: number): void {
    const id = `carried-${person}`;
    const prior = this.rows.get(id);
    this.rows.set(id, {
      id,
      version: (prior?.version ?? 0) + 1,
      at,
      kind: "user",
      text: "",
      untyped: true,
      incoming: { kind: "hidden" },
      carries: person,
      ...(turnId !== undefined ? { turnId } : {}),
    });
  }

  /// The waiting steers (or the one `promptId` names) were read: their rows say so.
  /// `readHere`: acpmux's `steer_read` said so, not a guess from what came next.
  private landSteer(promptId?: string, readHere = false): void {
    const read = this.waitingSteers.filter((waiting) => promptId === undefined || waiting.promptId === promptId);
    if (!read.length) return;
    this.waitingSteers = this.waitingSteers.filter((waiting) => !read.includes(waiting));
    for (const waiting of read) {
      const row = this.rows.get(waiting.rowId);
      if (row?.steer !== "waiting") continue;
      // Read where acpmux said: the words over it predate the read, so they stay there.
      const { steerOverReply, ...rest } = row;
      this.rows.set(row.id, {
        ...rest,
        version: row.version + 1,
        steer: "landed",
        ...(steerOverReply && !readHere ? { steerOverReply } : {}),
      });
    }
  }

  /// A compaction still running when its turn ends (Stop, agent exit, relaunch) or the next turn starts may never report its end: it is noted as failed so the row stops spinning, live and on reread. `inferred` lets a later real end (a forced Stop it outlived) take the row back; `mayGoOn` lets its next running note do so too, if on time.
  private settleCompactions(seq: number, mayGoOn = false) {
    for (const row of this.rows.compactionRows())
      if (row.compaction?.state === "running" && (row.seq ?? 0) < seq) {
        if (!mayGoOn) this.compactionHeardAt.delete(row.id);
        this.rows.set(row.id, {
          ...row,
          version: row.version + 1,
          compaction: { ...row.compaction, state: "failed", inferred: true },
        });
        // The turn of a steer sent during the compaction starts: its note moves under that steer now, where its live line stood, so its end only swaps words and never moves it later (74.8 px stray in chat-flow-shift-budget's compaction-steer; Leo, 2026-11-25: "layout shifts and awkward looking animations").
        if (mayGoOn && this.ownSteerBelow(row.id)) this.rows.placeAfterCurrent(row.id);
      }
  }

  /// The pane's open turn follows the one acpmux holds (hostTurnState.ts). A turn acpmux no longer runs closes; one it runs that the pane closed without seeing end reopens: a restart that adopted the running host continues the same turn with no new start log.
  private settleTurnWithHost(): void {
    if (this.replayThrough !== undefined) return;
    const state = hostTurnState(this.summary);
    if (state === "ended" && this.turnOpen) {
      if (this.promptAwaitsStart()) return;
      this.hostEndedTurn();
      return;
    }
    const turn = hostTurn(this.summary);
    if (state !== "runs" || !turn) return;
    if (turn.turnId !== undefined && this.endedTurns.has(turn.turnId)) return;
    if (!this.turnOpen) {
      this.turnOpen = true;
      this.turnEndSeen = false;
      this.turnStartedAtMs = undefined;
      this.turnModelHeardAtMs = undefined;
      if (turn.turnId !== undefined) this.runningTurnId = turn.turnId;
      if (!this.rows.has("typing"))
        this.rows.set("typing", { id: "typing", version: 1, at: Date.now(), kind: "typing" });
    }
    this.dateTurnFromHost();
  }

  /// The turn a prompt opened, start not yet come, while acpmux wakes the agent (a hibernated chat's `starting`) or just after: the wake's summaries hold no turn and say "idle" or "ready", which drew the chat idle between prompt and turn_started (Leo, 2026-11-25: "the compaction starting from idle should not go
  /// from thinking to idle potentially"). A refused prompt still ends by its records (turn_error, turn_result); past PROMPT_START_GRACE_MS from the prompt or wake's end the summary settles it, so a prompt that never starts cannot hold the chat working.
  private promptAwaitsStart(): boolean {
    if (this.turnPromptAtMs === undefined || this.turnStartedAtMs !== undefined) return false;
    const now = Date.now();
    if (this.summary?.starting === true) {
      this.wakeSeenAt = now;
      return true;
    }
    const since = Math.max(this.turnPromptAtMs + (this.clockOffset ?? 0), this.wakeSeenAt ?? -Infinity);
    const left = since + PROMPT_START_GRACE_MS - now;
    if (left <= 0) return false;
    if (this.promptStartTimer !== undefined) clearTimeout(this.promptStartTimer);
    this.promptStartTimer = setTimeout(() => {
      this.promptStartTimer = undefined;
      this.settleTurnWithHost();
      this.emit();
    }, left);
    return true;
  }

  /// The open turn's start record is outside the held page (attach mid-turn, restart adopting its host): the summary's `turn.startedAt` dates it, when it names that turn.
  private dateTurnFromHost(): void {
    const turn = hostTurn(this.summary);
    const startedAt = this.summary?.turn?.startedAt;
    if (!this.turnOpen || this.turnStartedAtMs !== undefined || !turn || typeof startedAt !== "number") return;
    if (turn.turnId !== undefined && this.runningTurnId !== undefined && turn.turnId !== this.runningTurnId) return;
    if (this.turnPromptAtMs !== undefined && startedAt < this.turnPromptAtMs) return;
    this.turnStartedAtMs = startedAt;
  }

  /// acpmux holds no turn while the pane holds one open: its end never reached the pane. The turn closes as its end would, with no summary row (no Stop, no typing dots). A late end record still settles it (`turn_end`, `turn_result`).
  private hostEndedTurn(): void {
    // Still showing a pre-attach kept tail whose turn acpmux now reports ended (`session_changed`
    // arrived before `_acpmux/attach` landed): end it provisionally so tool calls stay folded until
    // attach brings `turn_result`.
    if (
      this.drewKeptTail &&
      this.attachedGeneration !== this.selectionGeneration &&
      keptTurnFinished(this.summary) &&
      !this.keptTurnEnd
    )
      this.endKeptTurn(this.runningTurnId);
    this.turnOpen = false;
    this.turnEndSeen = true;
    this.turnStartedAtMs = undefined;
    this.turnModelHeardAtMs = undefined;
    this.turnPromptAtMs = undefined;
    this.turnPrompt = undefined;
    this.turnCompacts = false;
    this.turnTokens = undefined;
    this.turnTokenSplit = undefined;
    this.clearStop();
    this.interrupting = undefined;
    this.stoppingEnded();
    this.pauseAssistantSegment();
    this.streamingActivity = undefined;
    this.rows.delete("typing");
    this.rows.delete(TURN_RETRY);
  }

  /// A retry of the running turn's model request (`turn_retrying`): the `TURN_RETRY` row holds it, timed from the first retry since the model was last heard.
  private noteRetry(at: number, retry: AcpmuxTurnRetry): void {
    const row = this.rows.get(TURN_RETRY);
    this.rows.set(TURN_RETRY, {
      id: TURN_RETRY,
      version: (row?.version ?? 0) + 1,
      at: row?.retry ? row.at : at,
      kind: "typing",
      retry,
      ...(row?.retriedMs ? { retriedMs: row.retriedMs } : {}),
    });
  }

  /// The model answered again (`turn_heard`): retries end and their time adds to `retriedMs`.
  private retryHeard(at: number): void {
    const row = this.rows.get(TURN_RETRY);
    if (!row?.retry) return;
    this.rows.set(TURN_RETRY, {
      id: TURN_RETRY,
      version: row.version + 1,
      at: row.at,
      kind: "typing",
      retriedMs: (row.retriedMs ?? 0) + Math.max(0, at - row.at),
    });
  }

  /// Something not the agent's own lands mid-turn (prompt, steer, another agent's message, notice): a streaming reply keeps its row for the rest of its text, staying one message above it; later agent text starts below it.
  /// A reply already paused (background turn ended under it, then the person's prompt came) stays paused: the rest of the message continues in its row, one message one bubble.
  private holdAssistantSegment(): void {
    if (this.streamingAssistant) {
      this.assistantCut = true;
      return;
    }
    const paused = this.pausedReply;
    this.endAssistantSegment();
    this.pausedReply = paused;
  }

  /// Ends the reply's row at a non-step: the same message continues in it (`pausedReply`).
  private pauseAssistantSegment(): void {
    const row = this.streamingAssistant;
    const messageId = this.streamingAssistantMessageId;
    const paused = this.pausedReply;
    this.endAssistantSegment();
    if (row && messageId) this.pausedReply = { row, messageId };
    else this.pausedReply = paused;
  }

  /// Marks only claims whose phrase the last reply holds, so a cut or replaced reply draws none.
  private markClaims(msg: Record<string, unknown>): void {
    const row = this.lastReplyRow ? this.rows.get(this.lastReplyRow) : undefined;
    if (!row || row.kind !== "assistant" || !Array.isArray(msg.claims)) return;
    const text = row.text ?? "";
    const claims = readClaims(msg.claims).filter((claim) => text.includes(claim.text));
    if (claims.length) this.rows.set(row.id, { ...row, version: row.version + 1, claims });
  }

  /// An acpmux-timed model call goes on its output's row (waterfallSpans.ts `turnWork`);
  /// a re-read call is kept once.
  private timeModelCall(call: AcpmuxModelCall): void {
    const id = this.streamingActivity ?? this.streamingAssistant;
    const row = id === undefined ? undefined : this.rows.get(id);
    if (!row || row.modelCalls?.some((held) => held.lastTokenAt === call.lastTokenAt)) return;
    this.rows.set(id!, { ...row, version: row.version + 1, modelCalls: [...(row.modelCalls ?? []), call] });
  }

  private endAssistantSegment(): void {
    this.assistantCut = false;
    this.personCut = false;
    this.pausedReply = undefined;
    if (!this.streamingAssistant) return;
    const row = this.rows.get(this.streamingAssistant);
    if (row) this.rows.set(row.id, { ...row, version: row.version + 1, streaming: false });
    this.streamingAssistant = undefined;
    this.streamingAssistantMessageId = undefined;
  }

  /// Clears `streaming` on store-served assistant rows that were open when a step-boundary
  /// `usage_update` arrived on the hold, preserving row object identity while unchanged and
  /// resuming `streaming: true` if a late chunk grows the row's text.
  private applyStoreUsageSettled(rows: AcpmuxRow[]): AcpmuxRow[] {
    if (this.pendingStoreUsageAt !== undefined && rows.length > 0) {
      const settledAt = this.pendingStoreUsageAt;
      this.pendingStoreUsageAt = undefined;
      for (const row of rows) {
        if (
          row.kind === "assistant" &&
          row.streaming === true &&
          row.inBackground === undefined &&
          row.at <= settledAt
        ) {
          this.storeUsageSettled.set(row.id, row.text?.length ?? 0);
        }
      }
    }
    if (this.storeUsageSettled.size === 0) return rows;
    let changed = false;
    const out = rows.map((row) => {
      const settledLen = this.storeUsageSettled.get(row.id);
      if (settledLen === undefined) return row;
      const len = row.text?.length ?? 0;
      if (row.kind !== "assistant" || row.streaming !== true || row.inBackground !== undefined || len > settledLen) {
        this.storeUsageSettled.delete(row.id);
        this.storeUsageSettledRows.delete(row.id);
        return row;
      }
      changed = true;
      const cached = this.storeUsageSettledRows.get(row.id);
      if (cached && cached.sourceVersion === row.version) return cached.row;
      const settled: AcpmuxRow = { ...row, version: row.version + 1, streaming: false };
      this.storeUsageSettledRows.set(row.id, { sourceVersion: row.version, row: settled });
      return settled;
    });
    if (this.storeUsageSettled.size > 0) {
      const present = new Set(rows.map((row) => row.id));
      for (const id of this.storeUsageSettled.keys()) {
        if (!present.has(id)) {
          this.storeUsageSettled.delete(id);
          this.storeUsageSettledRows.delete(id);
        }
      }
    }
    return changed ? out : rows;
  }

  /// The selected chat's rows are in (attach or kept tail), or none is selected.
  private chatRead(): boolean {
    return !this.selectedSessionId || this.drewKeptTail || this.attachedGeneration === this.selectionGeneration;
  }

  private coldOpenDrawn: {
    sessionId: string;
    generation: number;
    tail: boolean;
    attached: boolean;
    failed: boolean;
  } | null = null;
  private adoptingSelectionGeneration = -1;

  private coldOpenState(sessionId: string) {
    if (
      this.coldOpenDrawn &&
      this.coldOpenDrawn.sessionId === sessionId &&
      this.coldOpenDrawn.generation === this.selectionGeneration
    ) {
      return this.coldOpenDrawn;
    }
    const next = {
      sessionId,
      generation: this.selectionGeneration,
      tail: false,
      attached: false,
      failed: false,
    };
    this.coldOpenDrawn = next;
    return next;
  }

  private coldOpenMustDraw(connection: string): boolean {
    const sessionId = this.selectedSessionId;
    if (!sessionId) return false;
    const drawn = this.coldOpenState(sessionId);
    if (connection === "failed") return !drawn.failed;
    if (this.attachedGeneration === this.selectionGeneration) return !drawn.attached;
    if (this.drewKeptTail) return !drawn.tail;
    if (this.adoptingSelectionGeneration === this.selectionGeneration) return !drawn.tail && !drawn.attached;
    return false;
  }

  private emit(connection = this.socket?.readyState === WebSocket.OPEN ? "connected" : "disconnected"): void {
    for (const check of this.runWaits) check();
    // A hidden page can't paint background streaming updates: keep only the newest reason;
    // showChanged() emits once visible. Never swallow the first cold-open/adoption milestones
    // (kept tail, live attach, or attach failure) for a newly selected chat, or an adopted spare
    // stalls `pane.painted` / `chatAttached` while hidden.
    if (!pageShown() && !this.replayMode && !this.coldOpenMustDraw(connection)) {
      this.observeWorking();
      this.hiddenEmit = connection;
      return;
    }
    if (!this.snapshotHold && this.selectedSessionId) {
      const drawn = this.coldOpenState(this.selectedSessionId);
      if (connection === "failed") drawn.failed = true;
      if (this.attachedGeneration === this.selectionGeneration) drawn.attached = true;
      if (this.drewKeptTail) drawn.tail = true;
    }
    this.scrollStorm.release();
    this.hiddenEmit = undefined;
    acpmuxPerf.timed("client.emit", () => this.emitNow(connection));
  }

  /// Counts turn boundaries; no snapshot.
  private observeWorking(working = this.workingNow()): void {
    const changed = this.drawnWorking !== working || this.drawnWorkingSession !== this.selectedSessionId;
    if (this.drawnWorking && !working && this.drawnWorkingSession === this.selectedSessionId) this.turnsEnded += 1;
    this.drawnWorking = working;
    this.drawnWorkingSession = this.selectedSessionId;
    if (changed && !pageShown())
      this.hiddenTurnListener?.({ sessionId: this.selectedSessionId, isWorking: working, turnsEnded: this.turnsEnded });
  }

  /// Same array while `this.sessions` is.
  private sessionEntryList(): AcpmuxSessionEntry[] {
    const kept = this.sessionEntriesOf;
    if (kept?.sessions === this.sessions) return kept.entries;
    const entryOf = (session: Session) => {
      let entry = this.sessionEntries.get(session);
      if (!entry) {
        entry = sessionEntry(session);
        this.sessionEntries.set(session, entry);
      }
      return entry;
    };
    const replaced = this.sessionsReplaced;
    this.sessionsReplaced = undefined;
    let entries: AcpmuxSessionEntry[];
    if (kept && replaced?.from === kept.sessions && replaced.to === this.sessions) {
      // In-place changes only: replace those entries; their positions feed sessionIndex.ts.
      entries = kept.entries.slice();
      for (const at of replaced.at) entries[at] = entryOf(this.sessions[at]!);
      noteReplaced(kept.entries, entries, replaced.at);
    } else entries = this.sessions.map(entryOf);
    this.sessionEntriesOf = { sessions: this.sessions, entries };
    return entries;
  }

  /// Every change after the first, plus the first if its model isn't the chat's. O(changes).
  private drawRunChanges(): void {
    const drawn = new Set<string>();
    const own = text(this.summary?.model);
    this.runChanges.forEach((change, index) => {
      if (index === 0 && !(own?.startsWith("claude-") && baseModel(own) !== baseModel(change.start.model))) return;
      const id = `${SESSION_START_ROW}-${change.seq}`;
      drawn.add(id);
      const existing = this.rows.get(id);
      if (existing?.sessionStart === change.start) return;
      this.rows.set(id, {
        id,
        version: (existing?.version ?? 0) + 1,
        at: change.at,
        seq: change.seq,
        kind: "sessionStart",
        sessionStart: change.start,
      });
    });
    for (const id of this.runChangeRows) if (!drawn.has(id)) this.rows.delete(id);
    this.runChangeRows = drawn;
  }

  /// Same object while summary and usage are, so the pane compares by identity; chunks change
  /// neither (HOT PATH AUDIT area F, W1; #34004: JSON compare cost O(summary) per chunk).
  private publishedSummary(
    summary: Record<string, any> | undefined,
    effort: any,
    limits: ReturnType<typeof subsessionLimits>,
  ): AcpmuxSnapshot["summary"] {
    const kept = this.publishedSummaryOf;
    const start = this.latestStart?.start;
    if (kept && kept.summary === summary && kept.usage === this.usage && kept.start === start) return kept.value;
    const value: AcpmuxSnapshot["summary"] = summary
      ? {
          sessionId: summary.sessionId,
          cwd: summary.cwd,
          turnCount: summary.turnCount,
          usage: this.usage,
          contextBreakdown: contextBreakdownOf(summary.contextBreakdown),
          usageStats: (this.summaryUsage = sameUsageStats(summary.usageStats, this.summaryUsage)),
          timeBreakdown:
            summary.timeBreakdown &&
            typeof summary.timeBreakdown === "object" &&
            Array.isArray(summary.timeBreakdown.categories) &&
            Array.isArray(summary.timeBreakdown.spans)
              ? summary.timeBreakdown
              : undefined,
          host: text(summary.host),
          machine: text(summary.machine),
          peer: text(summary.peer),
          hostKind: hostKind(summary.hostKind),
          composerStatus: readComposerStatus(summary.composerStatus),
          // Stable while unchanged (autoSession.ts).
          ...((this.publishedAuto = autoSessionOf(summary.autoSession, this.publishedAuto)) && {
            autoSession: this.publishedAuto,
          }),
          // acpmux names it `gitBranch` (at start).
          branch: text(summary.branch) ?? text(summary.gitBranch),
          worktree: text(summary.worktree),
          // Extra folders, for Session Info.
          additionalDirectories: summaryExtraFolders(summary.additionalDirectories),
          title: summary.title,
          // e.g. a fork's `kept` (sessionList.ts).
          titleSource: text(summary.titleSource),
          name: summary.name,
          displayName: text(summary.displayName),
          formerNames: formerNamesOf(summary.formerNames),
          icon: parseSessionIcon(summary.icon),
          goal: taskGoal(summary.goal),
          approvedPlan: approvedPlanOf(summary.approvedPlan),
          harness: summary.harness,
          family: typeof summary.family === "string" ? summary.family : undefined,
          agentInfo:
            summary.agentInfo && typeof summary.agentInfo === "object" && !Array.isArray(summary.agentInfo)
              ? summary.agentInfo
              : undefined,
          authSource: text(summary.authSource),
          baseUrl: text(summary.baseUrl),
          route: text(summary.route),
          settingsSources: summary.settingsSources,
          usageLimits: usageLimitsOf(summary.usageLimits) ?? text(summary.usageLimits),
          ...(summary.usageLimitsApply === false ? { usageLimitsApply: false } : {}),
          // acpmux sends null for a model-less harness.
          model: text(summary.model),
          // From Claude Code's last init line.
          ...(start ? { sessionStart: start } : {}),
          effort: effort?.currentValue ?? (!summary.configOptions ? text(summary.effort) : undefined),
          pendingEffort: text(summary.pendingEffort),
          // `audio` iff takesAudio.
          promptCapabilities: summary.agentCapabilities?.promptCapabilities && {
            ...summary.agentCapabilities.promptCapabilities,
            audio: takesAudio(summary.agentCapabilities.promptCapabilities, summary.configOptions),
          },
          steering: summary.steering === true,
          backgroundsWork: summary.backgroundsWork === true,
          queuePaused: summary.queuePaused === true,
          ...(text(summary.watching) ? { watching: text(summary.watching) } : {}),
          // Resumed by terminalMoveRow.ts.
          ...(text(summary.agentSessionId) ? { agentSessionId: text(summary.agentSessionId) } : {}),
          ...(bridgedWatch(summary) ? { bridged: true } : {}),
          ...(heldByTerminal(summary) ? { held: true } : {}),
          ...(terminalWatch(summary) ? { terminal: true } : {}),
          ...(Array.isArray(summary.mcpServers) ? { mcpServers: summary.mcpServers } : {}),
          ...(limits ? { subsessionLimits: limits } : {}),
          status: summary.status,
          ...stuckAttention(summary),
          enforcement: sessionEnforcement(summary.enforcement),
          openCodeAccess: summary.enforcement?.openCodeAccess === true,
          // Pi-style option copies are no modes.
          modes: permissionModes(liveModes(summary.modes, summary.currentModeId), summary.configOptions),
          configOptions: summary.configOptions,
          tools: chatTools(summary.tools),
          toolsMutable: summary.toolsMutable === true,
          // The Cloud v2 bridge's words: the page reads its refusal, start stage, machine and routes from here.
          ...(summary.cloudV2 ? { cloudV2: summary.cloudV2 } : {}),
        }
      : undefined;
    this.publishedSummaryOf = { summary, usage: this.usage, start, value };
    return value;
  }

  /// A `cleared` frame drawing no prior row object is a full replace (Leo, 2026-11-07:
  /// "It shouldn't need to completely re-render from scratch."). Counted per chat and cause in
  /// wire/flicker logs; O(rows) once per reset.
  private noteReplace(rows: readonly AcpmuxRow[]): void {
    const chat = this.selectedSessionId ?? this.missingSession;
    const cleared = this.cleared;
    this.drawn = { sessionId: chat, rows, peer: this.rowsPeer, generation: this.rowsGeneration };
    // The resync is drawn: its rebuilds are over.
    this.shownBefore = undefined;
    if (!cleared) return;
    this.cleared = undefined;
    if (chat === undefined || chat !== cleared.sessionId) return;
    const before = new Set(cleared.rows);
    if (rows.some((row) => before.has(row))) return;
    const count = (this.replaces.get(chat) ?? 0) + 1;
    this.replaces.set(chat, count);
    const detail = { sessionId: chat, cause: cleared.cause, rows: rows.length, before: cleared.rows.length, count };
    this.wire.lifecycle("transcript replaced", detail);
    noteTranscriptReplace(cleared.cause, rows.length === 0, count);
  }

  /// The rows a re-read of the chat on screen hid (a `cleared` cause in REREAD_CAUSES), while that re-read
  /// has drawn nothing: no attach landed since the reset, the chat is still the one selected, and it is
  /// neither missing nor refused. The switch hold (SWITCH_HOLD_MS) covered only its first 1.5 s; an attach
  /// slower than that (a machine coming back, acpmux busy after a restart) drew an empty transcript until it
  /// answered: `transcript-replace` with `blank: true` in Leo's NIGHTLY ("peer back: read again", 2026-11-30;
  /// Leo: "just preserve the thing that was there before"). Undefined draws `rows` as they are.
  private rowsWhileRereading(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] | undefined {
    const cleared = this.cleared;
    if (rows.length > 0 || !cleared || !REREAD_CAUSES.has(cleared.cause)) return undefined;
    if (cleared.sessionId === undefined || cleared.sessionId !== this.selectedSessionId) return undefined;
    if (cleared.landings !== this.attachLandings) return undefined;
    if (this.missingSession !== undefined || this.openRefusal !== undefined) return undefined;
    return cleared.rows;
  }

  /// Rows a reset hid, kept while rebuilds redraw the same chat (session, `createdAt`, machine:
  /// same seqs, same records) until the next frame; other rebuilds drop them.
  private shownRowsToKeep(): ReadonlyMap<string, AcpmuxRow> | undefined {
    const shown = this.shownBefore;
    if (!shown) return undefined;
    const same =
      shown.sessionId !== undefined &&
      shown.sessionId === this.selectedSessionId &&
      shown.generation !== undefined &&
      shown.generation === this.rowsGeneration &&
      shown.peer === this.rowsPeer;
    if (!same) {
      this.shownBefore = undefined;
      return undefined;
    }
    return new Map(shown.rows.map((row) => [row.id, row]));
  }

  /// Whole-transcript replaces on this page.
  transcriptReplaces(sessionId: string): number {
    return this.replaces.get(sessionId) ?? 0;
  }

  /// A v1 chat opened mid-turn folds its settled work at once (acpmux-book `open_fold`): rows
  /// held at first draw and attach are `readAtOpen` (turns.ts `withoutReadWork`) till turn end.
  /// Leo: "i see this rush and barrage of tool calls and message on a sort of "renewed-load"
  /// of chats. but they get folded/hidden anyways".
  private noteReadWork(working: boolean, fromStore: boolean): void {
    const session = this.selectedSessionId;
    let read = this.readWork;
    // Reselected or relisted mid-turn: keep reads (same row objects) until the new attach
    // says if the turn runs.
    if (read && !fromStore && read.session === session && read.generation !== this.selectionGeneration) {
      read = { ...read, generation: this.selectionGeneration, attached: false };
      this.readWork = read;
    }
    const settled = !read || read.attached || this.attachedGeneration === this.selectionGeneration;
    if (read && (fromStore || read.session !== session || (!working && settled))) {
      this.readWork = undefined;
      this.rows.readAtOpen = undefined;
      this.rows.restampRead(read.items.keys());
    }
    if (!working || fromStore || !session || this.replayThrough !== undefined) return;
    const attached = this.attachedGeneration === this.selectionGeneration;
    const current = this.readWork;
    if (current ? current.attached || !attached : !this.chatRead()) return;
    // The running turn starts after the last ended one.
    const rows = this.rows.sorted();
    let start = rows.length;
    // ends: `start` falls by one each pass, stopping at the last turn summary or 0.
    while (start > 0 && rows[start - 1]!.kind !== "turnSummary") start -= 1;
    const items = current?.items ?? new Map<string, number>();
    const changed: string[] = [];
    for (let at = start; at < rows.length; at += 1) {
      const row = rows[at]!;
      const count = row.kind === "activity" ? (row.items?.length ?? 0) : 0;
      if ((items.get(row.id) ?? -1) >= count) continue;
      items.set(row.id, count);
      changed.push(row.id);
    }
    this.readWork = { session, generation: this.selectionGeneration, attached, items };
    this.rows.readAtOpen = items;
    this.rows.restampRead(changed);
  }

  private emitNow(connection: string): void {
    if (this.closed && !this.replayMode && !(this.fedMode && !this.disposed)) return;
    if (this.snapshotHold) {
      this.snapshotHold.connection = connection;
      // Release draws all: drop frame batch.
      this.frameSnapshot = undefined;
      if (this.snapshotHold.untilEmit) this.releaseSnapshots(this.snapshotHold.key);
      return;
    }
    this.shownSessionId = this.selectedSessionId;
    // This snapshot has every event: drop the frame and `drawOtherChats` waits.
    this.frameSnapshot = undefined;
    clearTimeout(this.otherChatsDraw);
    this.otherChatsDraw = undefined;
    this.otherChatsSince = undefined;
    // New list: reread chats with moved counts. Not when fed (folded-ahead, restored tail,
    // guest): no connection; it'd reread every ask.
    if (!this.fedMode && this.askedSessions !== this.sessions) {
      this.askedSessions = this.sessions;
      this.asks.sessions(this.sessions);
    }
    this.settleTailMidTurn();
    const summary = this.summary;
    const limits = subsessionLimits(summary?.subsessionLimits);
    const working = this.workingNow(summary);
    this.observeWorking(working);
    // Not working: no Stop pending, event or not.
    if (!working && this.replayThrough === undefined) this.stoppingEnded();
    const effort = (summary?.configOptions ?? []).find((option: any) => !!option && isEffortOption(option));
    this.placeScrolledSince();
    this.placeSince();
    // Store chats: rows/chatSource.ts.
    const fromStore = this.chatRows.view(this.selectedSessionId);
    this.noteReadWork(working, fromStore !== undefined);
    const baseRows =
      fromStore !== undefined
        ? fromStore.tailTurnId !== undefined &&
          fromStore.tailTurnId === this.keptStoreTurn &&
          !working &&
          keptTurnFinished(summary) &&
          summary?.turn === null
          ? withKeptStoreTurnEnd(fromStore.rows, fromStore.tailTurnId)
          : fromStore.rows
        : this.rows.sorted();
    const actualRows =
      fromStore !== undefined && (this.storeUsageSettled.size > 0 || this.pendingStoreUsageAt !== undefined)
        ? this.applyStoreUsageSettled(baseRows)
        : baseRows;
    // Only rail-jump windows have placeholders.
    const placeholders = this.indexedPlaceholders;
    const actualIds = placeholders?.size ? new Set(actualRows.map((row) => row.id)) : undefined;
    const indexedRows = actualIds ? [...placeholders.values()].filter((row) => !actualIds.has(row.id)) : [];
    // Placeholders (prompt text only) go in at their seq, keeping rail slots as a sparse page fills.
    // Held rows keep `OrderedRows` order: most lack `seq`, so a seq sort piled them after footers.
    const rowsToDraw =
      indexedRows.length === 0
        ? actualRows
        : withPlaceholders(actualRows, indexedRows, (row) =>
            fromStore ? (row.seq ?? Number.POSITIVE_INFINITY) : this.rows.orderOf(row.id),
          );
    // A re-read of the chat on screen that has drawn nothing yet keeps its rows up (`rowsWhileRereading`).
    const rereading = this.rowsWhileRereading(rowsToDraw);
    let shownRows: AcpmuxRow[];
    if (rereading) {
      const { cause: _cause, landings: _landings, ...shown } = this.cleared!;
      this.drawn = shown;
      shownRows = rereading as AcpmuxRow[];
    } else {
      // Rows read again from another source (a reset of the same chat, the store's window for v1's rows or
      // back) keep the keys they were drawn under (rows/keptKeys.ts).
      const chat = this.selectedSessionId ?? this.missingSession;
      const sourceTurned =
        this.drawn !== undefined && this.drawn.sessionId === chat && this.drawnFromStore !== (fromStore !== undefined);
      const before =
        this.cleared && this.cleared.sessionId === chat
          ? this.cleared.rows
          : sourceTurned
            ? this.drawn?.rows
            : undefined;
      this.drawnFromStore = fromStore !== undefined;
      shownRows = this.keptKeys.draw(chat, rowsToDraw, before);
      this.noteReplace(shownRows);
    }
    const progressSource = this.subagents.progressSource;
    markAgentProgressSource(shownRows, progressSource);
    const changedProgress = progressSource.takeChangedProgress();
    const canLoadOlder = fromStore
      ? fromStore.canLoadOlder
      : this.seqHistoryLeft() || this.nativeBefore() !== undefined;
    const earlierPrompts = this.shownEarlierPrompts();
    const promptCount = this.promptCountAwaited();
    const noOlderTurns = this.hasNoOlderTurns(canLoadOlder, shownRows, earlierPrompts.length);
    this.listener({
      type: "snapshot",
      protocolVersion: 1,
      ...(this.replayThrough === undefined
        ? {
            autoResume: autoResumeStatus(summary?.retry, this.autoResumedAttempt),
            capacityWait: readCapacityWait(summary?.capacityWait),
          }
        : {}),
      rows: shownRows,
      ...(this.supersededRowIds.size > 0
        ? {
            supersededRows: [...this.supersededRowIds],
          }
        : {}),
      subagentViews: this.publishedSubagentViews(),
      ...(Object.keys(changedProgress).length > 0 ? { subagentProgress: changedProgress } : {}),
      subagentStructureVersion: progressSource.structureVersion,
      sessions: (this.drawnSessions = this.sessionEntryList()),
      browserWorkspaces: this.browserWorkspaces,
      peers: this.peers,
      peerKinds: this.peerKinds,
      peerCloudRegistries: this.peerCloudRegistries,
      peerConnected: this.peerConnected,
      peerStates: this.peerStates,
      peerLinks: this.peerLinks,
      peerResources: this.peerResources,
      peerGroups: this.peerGroups,
      defaultMachine: this.defaultMachine,
      ...(this.forkedAtSeq !== undefined ? { forkedAtSeq: this.forkedAtSeq } : {}),
      ...(this.surge ? { surge: this.surge } : {}),
      summary: this.publishedSummary(summary, effort, limits),
      ...(this.startupAdmission ? { startupAdmission: this.startupAdmission } : {}),
      connection,
      ...(this.daemonWaitingSince !== undefined ? { daemonWaitingSince: this.daemonWaitingSince } : {}),
      ...(this.forkPendingSince !== undefined && this.forkPendingFrom === this.actingSessionId
        ? {
            forkPending: {
              since: this.forkPendingSince,
              ...(this.forkPendingSwitch ? { switching: true as const } : {}),
            },
          }
        : {}),
      origin: this.origin,
      ...(this.listedSessions ? { listedSessions: true as const } : {}),
      ...(this.listedSessions && !this.fedMode && !this.replayMode && !this.sessionPages.holdsAll
        ? { sessionsWindowed: true as const }
        : {}),
      ...(this.drewKeptTail ? { drewKeptTail: true as const } : {}),
      ...(!working && this.tailMidTurnShown() ? { tailMidTurn: true as const } : {}),
      ...(this.peerCopy
        ? {
            peerCopy: {
              peer: this.peerCopy.peer,
              capturedAt: this.peerCopy.capturedAt,
              offline: this.peerCopy.offline,
            },
          }
        : {}),
      ...(this.chatRead() ? { chatRead: true as const } : {}),
      ...(this.selectedSessionId && this.attachedGeneration === this.selectionGeneration
        ? { chatAttached: true as const }
        : {}),
      ...(this.settled &&
      this.settled.sessionId === this.selectedSessionId &&
      this.settled.generation === this.selectionGeneration &&
      this.attachedGeneration === this.selectionGeneration
        ? { settled: { lastSeq: this.settled.lastSeq, forkSeqs: this.settled.forkSeqs } }
        : {}),
      ...(this.extensions.includes("acp.trust.set") ? { answersTrust: true } : {}),
      ...(this.ownerCloud ? { ownerCloud: true as const } : {}),
      ...(this.extensions.includes(MCP_RECONNECT_METHOD) ? { reconnectsMcp: true } : {}),
      sessionId: this.selectedSessionId,
      // A replayed turn is history: no live "Working for" clock.
      isWorking: working,
      ...(working && this.turnStartedAtMs !== undefined ? { turnStartedAtMs: this.turnStartedAtMs } : {}),
      ...(working && this.turnModelHeardAtMs !== undefined ? { turnModelHeardAtMs: this.turnModelHeardAtMs } : {}),
      // Ghost text: idle, not seeking.
      ...(this.promptSuggestion && !working && this.replayThrough === undefined
        ? { promptSuggestion: this.promptSuggestion }
        : {}),
      turnsEnded: this.turnsEnded,
      // A Stop whose turn has not ended yet (`stoppingAfterSeq`).
      ...(working && this.stoppingAfterSeq !== undefined ? { stopping: true as const } : {}),
      ...(working && this.turnPrompt ? { turnPrompt: this.turnPrompt } : {}),
      ...(this.replayThrough === undefined && this.turnTokens ? { turnTokens: this.turnTokens } : {}),
      ...(this.replayThrough === undefined && this.turnTokens && this.turnTokenSplit
        ? { turnTokenSplit: this.turnTokenSplit }
        : {}),
      // Only peers need clock correction.
      ...(summary?.peer && this.clockOffset !== undefined ? { clockOffsetMs: this.clockOffset } : {}),
      canFork: this.canFork,
      ...(this.canFork && this.capabilities?.has(SUBAGENT_FORK_CAPABILITY) ? { canForkSubagent: true as const } : {}),
      ...(this.features.has(SIDE_CHAT_FEATURE) ? { sideChatOnMachine: true as const } : {}),
      canHandoff: this.handoffSupported,
      handoff: this.handoff.state,
      permissionGroups: this.permissions.state,
      queue: fromStore?.queue ?? this.shownQueue(),
      ...(this.queueApproval ? { queueApproval: true } : {}),
      ...(this.queueWithdrawn.length ? { queueWithdrawn: this.queueWithdrawn } : {}),
      // 2+ unread steers: one card for others'.
      ...(this.waitingSteers.length > 1 ? { waitingSteers: this.steerRowIds() } : {}),
      ...(this.waitingSteers.length > 1 && this.newestOwnSteer() ? { newestOwnSteer: this.newestOwnSteer() } : {}),
      ...(this.rows.get(SINCE_DIVIDER)?.since && { sinceKey: this.rows.get(SINCE_DIVIDER)!.since!.key }),
      ...(this.rows.get(SINCE_DIVIDER)?.since && this.since?.lands && { sinceLands: true as const }),
      permission: this.pendingPermission,
      ...(this.pendingPermission && this.waitingPermissions.size > 0
        ? { permissionsWaiting: this.waitingPermissions.size, permissionsQueued: this.queuedPermissions() }
        : {}),
      secret: this.pendingSecret,
      asks: this.asks.list(),
      groupedAsks: this.asks.listGrouped(),
      catalog: NO_CATALOG,
      commands: this.commands,
      canLoadOlder,
      ...(noOlderTurns ? { noOlderTurns: true } : {}),
      ...(this.pagesByTurnWindow() ? { turnWindowHistory: true } : {}),
      ...(earlierPrompts.length ? { earlierPrompts } : {}),
      ...(promptCount !== undefined ? { promptCount } : {}),
      historyFrom: this.firstSeq,
      heldFromAt: this.events[0]?.at,
      ...(this.newerLeft && !fromStore
        ? { canLoadNewer: true, historyThrough: this.newerLeft.after, laterPrompts: this.shownLaterPrompts() }
        : {}),
      missingSession: this.selectedSessionId ? undefined : this.missingSession,
      unavailable: this.unavailableNow(),
      openRefusal: this.selectedSessionId ? undefined : this.openRefusal,
      missingReason: this.selectedSessionId ? undefined : this.missingReason,
      liveChat: this.liveAdopt && {
        canFork: this.liveAdopt.canFork,
        command: this.liveAdopt.command,
      },
      liveTakeOver: this.liveTakeOverFor === this.selectedSessionId ? this.liveTakeOver : undefined,
    });
  }

  snapshot(): void {
    this.emit();
  }
  /** Newest record seq, for perf capture size. */
  get eventSeq(): number {
    return this.lastSeq;
  }
  /** The session this pane shows, if any. */
  get selectedSession(): string | undefined {
    return this.selectedSessionId;
  }
  /** The host-bound session this pane was opened for, if any (not a transient fallback). */
  get boundSession(): string | undefined {
    return this.host.sessionId;
  }
  /// A held send must still own the selected chat and the chat the pane acts on.
  /// During an attach hold these can differ, so neither is sufficient alone.
  matchesForkSource(sessionId: string): boolean {
    return this.selectedSessionId === sessionId && this.actingSessionId === sessionId;
  }
  /** `send`'s `shown`; none mid-start. */
  get startedSession(): string | undefined {
    return this.creating ? undefined : this.selectedSessionId;
  }
  /// Latest new chat and its start visit, whose prior sends are its own (startingSends.ts
  /// `startingIn`).
  startedChat: { sessionId: string; visit: number } | undefined;
  /** New on every (re)selection. */
  get selectionToken(): number {
    return this.selectionGeneration;
  }
  /** Whether the last selection change was a fallback off `sessionId`. */
  fellBackFrom(sessionId: string | undefined): boolean {
    return (
      sessionId !== undefined &&
      this.fallback?.from === sessionId &&
      this.fallback.generation === this.selectionGeneration
    );
  }
  /** Purge removing selection. */
  get purgeInFlight(): boolean {
    return this.purgingSessionId !== undefined;
  }
  /** Event copy for the inspector. */
  sessionEvents(): EventRecord[] {
    // Thinned updates name their replacer.
    return this.events.map((event) => {
      const by = thinnedRecords.get(event);
      if (by === undefined) return event;
      const params = event.msg.params;
      const update = { ...params.update, _cmux: { contentSupersededBySeq: by } };
      return { ...event, msg: { ...event.msg, params: { ...params, update } } };
    });
  }
  /** Message's rows, oldest first; `message=<id>` links use them (links.ts). */
  rowsOfMessage(messageId: string): readonly string[] {
    return this.messageRows.get(messageId) ?? [];
  }
  /** A pending `create`: Sends wait and go to the new chat, not the one shown. */
  private creating?: Promise<string | undefined>;

  /// Uploads big attachments (sendUploads.ts).
  uploadForSend?: (chips: ComposerAttachment[], prompt: SendPrompt) => Promise<SendUploadResult>;
  /// Bound tickets by prompt; only these upload.
  private boundSendTickets = new Map<string, { sessionId: string; ticket: Promise<string | undefined> }>();
  /// Settles a Trust-held start on leave.
  private cancelTrustStart?: () => void;

  /// A mode picked before a `startsOnSend` chat's first send; ensureSession applies it before the
  /// prompt (cf. harnessSwitch.ts). `ticket`: click gesture. Failed start keeps it; reselect drops it.
  private heldStartMode?: { modeId: string; ticket?: Promise<string | undefined>; generation: number };
  holdStartMode(modeId: string, ticket?: Promise<string | undefined>): void {
    this.heldStartMode = { modeId, ticket, generation: this.selectionGeneration };
  }
  /// Next start is Auto's (App.tsx `autoSendGate`): `autoPlace` may await a new machine
  /// (hub/admission.rs).
  private autoPlaceStart?: number;
  holdAutoPlace(on: boolean): void {
    this.autoPlaceStart = on ? this.selectionGeneration : undefined;
  }

  /// Harness a sessionless first send starts.
  get startHarness(): string | undefined {
    return this.host.harness;
  }

  /// Steering capability, harness, and available commands of the selected session, read when a
  /// deferred or starting send drains so non-steering harnesses and Claude slash commands queue cleanly.
  get deferredSteerTarget(): {
    steering?: boolean;
    harness?: string;
    commands: readonly SlashCommand[];
  } {
    return {
      steering: this.summary?.steering,
      harness: this.summary?.harness ?? this.host.harness,
      commands: this.commands,
    };
  }

  async ensureSession(keepHold?: { key?: number }): Promise<string | undefined> {
    if (this.missingSession && !this.selectedSessionId) throw new Error(translate("error.notOpen"));
    // Never misroute a refused start to the prior chat or default harness.
    if (this.creating || !this.selectedSessionId) {
      const generation = this.selectionGeneration;
      if (this.heldStartMode?.generation !== generation) this.heldStartMode = undefined;
      // A refused peer start stays sessionless; next Send retries it, not local.
      const sessionId = await (this.creating ??
        this.create(
          this.host.harness,
          this.host.peer ? this.host.cwd : undefined,
          this.host.peer,
          false,
          undefined,
          false,
          true,
          undefined,
          keepHold,
        ));
      // Throws so the app's preflight stops before send() re-ensures. `superseded`: another chat
      // was picked mid-start; App.tsx stays silent.
      if (!sessionId)
        throw Object.assign(new Error(translate("error.notOpen")), {
          superseded: this.closed || generation !== this.selectionGeneration,
        });
      // Newest pick, including mid-start ones, goes to this start's session, never the selected one
      // (a held Bypass must not leak); picks after create() while it's selected count too.
      const pick = this.heldStartMode;
      const held =
        pick &&
        (pick.generation === generation ||
          (pick.generation === this.selectionGeneration && this.selectedSessionId === sessionId))
          ? pick
          : undefined;
      // Already its mode: skip (harnessSwitch.ts).
      const has = this.summary?.sessionId === sessionId && this.summary.modes?.currentModeId === held?.modeId;
      if (held && has) this.heldStartMode = undefined;
      else if (held) {
        this.heldStartMode = undefined;
        const ticket = await held.ticket?.catch(() => undefined);
        // Refusal shown; prompt still goes.
        await this.request("session/set_mode", { sessionId, modeId: held.modeId, ...gestureMeta(ticket) }).catch(
          (error: unknown) => {
            this.notice(switchFailedText("mode", held.modeId, error));
          },
        );
      }
      return sessionId;
    }
    return this.selectedSessionId;
  }

  /// Warms one agent per recent warmable-folder project (`isWarmableCwd`); old daemons reject it.
  async warmRecentProjects(limit = 3): Promise<void> {
    const ids: string[] = [];
    const seen = new Set<string>();
    // Real activity: warming bumps `updatedAt`.
    const recent = (session: Record<string, any>) => summaryActivityAt(session) ?? 0;
    for (const session of [...this.sessions].sort((a, b) => recent(b) - recent(a))) {
      const cwd = typeof session.cwd === "string" ? session.cwd : "";
      // No home/private: warmFolders.ts
      if (!cwd || seen.has(cwd) || !isWarmableCwd(cwd)) continue;
      seen.add(cwd);
      ids.push(session.sessionId);
      if (ids.length >= limit) break;
    }
    if (!ids.length) return;
    await this.request("_acpmux/warm", { sessionIds: ids, limit }).catch(() => undefined);
  }
  /// Sends a prompt; `promptId` keys its row (`local-<promptId>`), kept across a harness start
  /// (harnessSwitch.ts). `accepted` runs once acpmux takes it; on an earlier refusal the
  /// composer keeps it, no bubble, and the transcript names why.
  /// `ticket`: gesture kept through folder trust (heldPrompt.ts), sent as `_meta.cmuxGesture`
  /// (host strips it); else a shown chat's send binds the Enter/click first.
  /// `steer`: read at the agent's step end, else queued. Only Stop stops (Leo 2026-10-20): no
  /// `_meta.acpmux.interrupt`, no `_meta.acpmux.resend` (#22881, AgentPanePromptRelay.swift).
  /// Taken suggestion (Tab, Right-arrow): next prompt says `_meta.acpmux.promptSuggestion:
  /// "taken"`, even if edited (`suggestion_gate.rs`).
  takeSuggestion(): void {
    this.suggestionTaken = this.promptSuggestion !== undefined;
  }

  /// `chat.typing`; acpmux gets no text.
  typing(text: string, sessionId?: string): void {
    this.presence.typed(text, sessionId);
  }

  /// Binds the current gesture to one prompt before waits; single-use, per prompt id; the host
  /// refuses ticketless frames. Bound to a shown chat (`sessionId`, AgentPaneGestureIntent),
  /// only its prompt redeems it and may hold large uploads (sendUploads.ts); unbound: inline.
  bindSendGesture(
    promptId: string = crypto.randomUUID(),
  ): { promptId: string; ticket: Promise<string | undefined> } | undefined {
    const sessionId = this.creating ? undefined : this.selectedSessionId;
    const ticket = reservePromptGesture(promptId, sessionId);
    if (sessionId) this.boundSendTickets.set(promptId, { sessionId, ticket });
    if (this.boundSendTickets.size > BOUND_SEND_TICKETS_KEPT)
      this.boundSendTickets.delete(this.boundSendTickets.keys().next().value!);
    return { promptId, ticket };
  }

  /// Resumes via send (handoff, Cloud turn); no bubble for Codex's empty continuation.
  resumeInterrupted(
    sessionId: string,
    promptId: string,
    ticket?: string,
    stillCurrent: () => boolean = () => true,
  ): Promise<string | undefined> {
    if (this.closed || this.selectedSessionId !== sessionId || this.shownSessionId !== sessionId || this.workingNow())
      return Promise.reject(new Error(translate("error.notOpen")));
    const generation = this.selectionGeneration;
    const harness = this.summary?.harness;
    const current = () =>
      !this.closed &&
      generation === this.selectionGeneration &&
      this.selectedSessionId === sessionId &&
      this.shownSessionId === sessionId &&
      !this.workingNow() &&
      this.summary?.harness === harness &&
      stillCurrent();
    // Refusal also frees its Cloud turn claim.
    return this.send("", [], promptId, () => undefined, ticket, false, undefined, current);
  }

  async send(
    input: string,
    attachments: ComposerAttachment[] = [],
    promptId: string = crypto.randomUUID(),
    accepted?: () => void,
    ticket?: string | Promise<string | undefined>,
    steer = false,
    /// Acked by acpmux: page may close.
    onTaken?: () => void,
    emptyContinuation?: () => boolean,
  ): Promise<string | undefined> {
    const reserved = ticket ?? this.bindSendGesture(promptId)?.ticket;
    this.presence.stopTyping();
    const suggestionTaken = this.suggestionTaken;
    this.suggestionTaken = false;
    this.untakenSends += 1;
    let untaken = true;
    // Ahead of files or behind one: later sends wait, so none overtakes.
    const behind = attachments.some(isBehindSend) || this.aheadWaiting > 0;
    const before = this.aheadTail;
    let release: (() => void) | undefined;
    if (behind) {
      this.aheadWaiting += 1;
      this.aheadTail = new Promise<void>((resolve) => (release = resolve));
    }
    const settle = () => {
      if (untaken) this.untakenSends -= 1;
      untaken = false;
      if (!release) return;
      this.aheadWaiting -= 1;
      release();
      release = undefined;
    };
    // Ahead of files (composer cleared): a refusal fails its row.
    const aheadIn = behind && !this.creating ? this.selectedSessionId : undefined;
    // Snapshot hold carried across ensureSession -> select -> first prompt row so a new chat never
    // flashes an empty attached frame before its first prompt row is placed.
    const sendHold: { key?: number } = {};
    const releaseSendHold = () => {
      if (sendHold.key === undefined) return;
      const key = sendHold.key;
      sendHold.key = undefined;
      this.releaseSnapshots(key);
    };
    try {
      // Shows sent now (composer/sendBehind.ts); goes once each file is a chip, after earlier waiters.
      if (behind) {
        const settled = await this.sendAheadOfFiles(input, attachments, promptId, steer, before);
        if (!settled) return undefined;
        attachments = settled;
      }
      return await this.sendNow(
        input,
        attachments,
        promptId,
        accepted,
        reserved,
        steer,
        settle,
        onTaken,
        suggestionTaken,
        emptyContinuation,
        sendHold,
        releaseSendHold,
      );
    } catch (error) {
      const drawn = this.aheadDrawn.get(promptId);
      const rowId = `local-${promptId}`;
      // Refused pre-redraw: ahead row fails, kept.
      if (aheadIn && drawn && (this.rows.get(rowId) === drawn || !this.rows.has(rowId))) {
        this.aheadDrawn.delete(promptId);
        this.queue = this.queue.filter((entry) => entry !== drawn);
        const at = "at" in drawn ? drawn.at : Date.now();
        this.failAheadRow(aheadIn, { promptId, input, attachments, at }, failedSendText(error, false, attachments));
        return undefined;
      }
      throw error;
    } finally {
      releaseSendHold();
      settle();
      this.dropAheadDrawing(promptId);
    }
  }

  /// `sendAheadOfFiles` drawings by prompt; send draws over them, else they go when it ends.
  private aheadDrawn = new Map<string, AcpmuxRow | QueuedPrompt>();
  /// Untaken ahead/behind prompts and their tail; new sends go after it (`send`).
  private aheadWaiting = 0;
  private aheadTail: Promise<void> = Promise.resolve();
  private dropAheadDrawing(promptId: string): void {
    const drawn = this.aheadDrawn.get(promptId);
    if (!drawn) return;
    this.aheadDrawn.delete(promptId);
    const rowId = `local-${promptId}`;
    let changed = false;
    if (this.rows.get(rowId) === drawn) {
      this.rows.delete(rowId);
      this.optimisticPromptRows.delete(promptId);
      this.optimisticPromptTexts.delete(promptId);
      this.promptRowKeys.delete(promptId);
      changed = true;
    }
    if (this.queue.includes(drawn as QueuedPrompt)) {
      this.queue = this.queue.filter((entry) => entry !== drawn);
      changed = true;
    }
    if (changed) this.emit();
  }

  /// Draws a prompt sent ahead of attaching files (or behind one; composer/sendBehind.ts) as sent
  /// at once; sends it once files are chips and prior prompts went. Leo, 2026-11-17:
  /// "JUST MAKE IT LOOK LIKE IT'S SENT OR JUST SEND IT". Undefined if a file failed (row fails,
  /// Retry keeps what attached) or the chat left (kept unsent, unsentPrompts.ts).
  private async sendAheadOfFiles(
    input: string,
    attachments: ComposerAttachment[],
    promptId: string,
    steer: boolean,
    /// Settles when earlier waiters settle.
    before: Promise<void> = Promise.resolve(),
  ): Promise<ComposerAttachment[] | undefined> {
    const sessionId = this.creating ? undefined : this.selectedSessionId;
    const generation = this.selectionGeneration;
    const at = Date.now();
    // Name pending files; link once done.
    const shown = attachments.map((chip) => (isBehindSend(chip) ? { ...chip, path: chip.path ?? chip.name } : chip));
    const { inline, text } = sentPromptShape(input, shown, { dropped: () => false });
    const queued = Boolean(sessionId) && !steer && this.workingNow();
    if (sessionId && queued) {
      const entry = queuedEntry(
        promptId,
        text,
        false,
        true,
        attachedImages(attachments),
        undefined,
        undefined,
        queuedInlineParts(shown, inline?.parts),
      );
      this.queue = [...this.queue.filter((each) => each.id !== promptId), entry];
      this.aheadDrawn.set(promptId, entry);
    } else if (sessionId) {
      this.drawSentAhead(sessionId, promptId, input, attachments, steer, false);
    }
    if (sessionId) this.emit();
    const standIns = attachments.filter(isBehindSend).map((chip) => chip.id);
    const [{ attachments: settled, error }] = await Promise.all([settleAllBehindSend(attachments), before]);
    const here = generation === this.selectionGeneration && this.selectedSessionId === sessionId;
    if (error === undefined && (here || !sessionId)) return settled;
    if (!sessionId) throw new Error(error);
    this.aheadDrawn.delete(promptId);
    if (here) {
      // File failed: row fails, kept unsent (Edit, Remove, Details, Retry; survives reload).
      this.queue = this.queue.filter((entry) => entry.id !== promptId);
      // Retry fails again rather than send without the file; re-drop it from Edit.
      const went = new Map(settled.map((chip) => [chip.id, chip]));
      for (const id of standIns) if (!went.has(id)) sendBehind(id, Promise.resolve({ error: error! }));
      const kept = shown.map((chip) => went.get(chip.id) ?? chip);
      this.failAheadRow(sessionId, { promptId, input, attachments: kept, at }, error!);
      return undefined;
    }
    // Chat left: kept there as unsent.
    this.keepUnsent(sessionId, { promptId, input, attachments: settled, at });
    return undefined;
  }

  /// Pre-draws a bubble (`sendAheadOfFiles`, `asksBeforeSend`); send overdraws it, or
  /// `dropAheadDrawing` removes it.
  private drawSentAhead(
    sessionId: string,
    promptId: string,
    input: string,
    attachments: ComposerAttachment[],
    steer: boolean,
    emit = true,
  ): void {
    const rowId = `local-${promptId}`;
    const at = Date.now();
    const shown = attachments.map((chip) => (isBehindSend(chip) ? { ...chip, path: chip.path ?? chip.name } : chip));
    const { inline, text, pasted } = sentPromptShape(input, shown, { dropped: () => false });
    const drawn: AcpmuxRow = {
      id: rowId,
      version: (this.rows.get(rowId)?.version ?? 0) + 1,
      at,
      kind: "user",
      text,
      ...(pasted.length ? { pasted } : {}),
      ...(inline ? { inlineParts: inline.parts } : {}),
      ...(attachments.some((chip) => !isBehindSend(chip)) ? { images: attachedImages(attachments) } : {}),
      pending: true,
      delivery: { state: "sending", promptId, sessionId, sentAt: at, ...(steer ? { queued: true } : {}) },
    };
    this.rows.set(rowId, drawn);
    this.aheadDrawn.set(promptId, drawn);
    this.promptRowKeys.set(promptId, rowId);
    this.optimisticPromptRows.set(promptId, rowId);
    this.optimisticPromptTexts.set(promptId, text);
    // Perf span (perfReporter.ts); cheap off.
    acpmuxPerf.markSend(() => this.perfSendInfo(sessionId, rowId));
    if (emit) this.emit();
  }

  /// Draw the bubble first? Shown idle chat, new prompt (not Retry), and an unread handoff pending.
  private asksBeforeSend(
    promptId: string,
    _steer: boolean,
    emptyContinuation?: () => boolean,
    startingSession?: string,
  ): boolean {
    if (emptyContinuation || !sendDrawsBeforeAsks() || this.aheadDrawn.has(promptId)) return false;
    const sessionId = startingSession ?? (this.creating ? undefined : this.selectedSessionId);
    if (!sessionId || (!startingSession && this.shownSessionId !== sessionId) || this.rows.has(`local-${promptId}`))
      return false;
    if (this.workingNow() || this.queue.length > 0) return false;
    return this.handoffSupported && !this.handoff.state.ready;
  }

  /// Draw the bubble before the Send's uploads? The shown idle chat, a prompt not drawn yet.
  private drawsBeforeUploads(
    promptId: string,
    sessionId: string,
    steer: boolean,
    emptyContinuation?: () => boolean,
  ): boolean {
    if (emptyContinuation || !sendDrawsBeforeAsks() || this.aheadDrawn.has(promptId)) return false;
    if (this.shownSessionId !== sessionId || this.selectedSessionId !== sessionId) return false;
    if (this.rows.has(`local-${promptId}`)) return false;
    return steer || !(this.workingNow() || this.queue.length > 0);
  }

  /// Fails an ahead row with `error`; host keeps it unsent (unsentPrompts.ts).
  private failAheadRow(sessionId: string, record: UnsentPromptRecord, error: string): void {
    const failedAt = Date.now();
    const kept: UnsentPromptRecord = { ...record, error, failure: { hop: "connection", error, failedAt } };
    this.keepUnsent(sessionId, kept);
    // Other chat shown: store restores later.
    if (this.selectedSessionId !== sessionId) return;
    this.drawUnsentRow(sessionId, kept);
    // Not from store: acpmux's echo replaces it.
    this.restoredUnsent.delete(record.promptId);
    this.emit();
  }

  /// WEB-SWAP: reload would lose an untaken or Retry-only prompt (pages/shared/webSwap.ts).
  swapHold(): string | null {
    if (this.untakenSends > 0) return "composer.send-untaken";
    return this.failedPrompts.size ? "composer.send-failed" : null;
  }

  /// Unread steers' text: Send Now releases them for Computer Use (CMUX-682).
  waitingSteerTexts(): string[] {
    return this.waitingSteers.flatMap((waiting) => {
      const row = this.rows.get(waiting.rowId);
      return row && "text" in row && typeof row.text === "string" ? [row.text] : [];
    });
  }

  /// A failed row's Retry text, unconsumed so Retry can be held (CMUX-682).
  failedPromptText(rowId: string): string | undefined {
    return this.failedPrompts.get(rowId)?.input;
  }

  private async sendNow(
    input: string,
    attachments: ComposerAttachment[],
    promptId: string,
    accepted: (() => void) | undefined,
    ticket: string | Promise<string | undefined> | undefined,
    steer: boolean,
    /// acpmux took it: the page no longer holds the only copy.
    tookIt: () => void,
    onTaken?: () => void,
    /// Set by `takeSuggestion`.
    suggestionTaken = false,
    emptyContinuation?: () => boolean,
    sendHold?: { key?: number },
    releaseSendHold?: () => void,
  ): Promise<string | undefined> {
    const trustCancellation = this.trustCancellation;
    /// Pre-handoff id; send ticket binds to it.
    const ownPromptId = promptId;
    // `data:` images go as images, never base64 text (inlineImages.ts, Leo 2026-10-20).
    ({ text: input, attachments } = liftInlineImages(input, attachments));
    // Draw before the Cloud ask (Leo, 2026-11-25: "when you press enter, the stuff should
    // just start playing. we dont need to wait/get blocked by anything on rendering").
    if (this.asksBeforeSend(promptId, steer, emptyContinuation))
      this.drawSentAhead(this.selectedSessionId!, promptId, input, attachments, steer);
    // Wait until the switched-to chat shows.
    // ends: each hold ends by its limit (holdSnapshots' timer) or close.
    while (this.snapshotHold && this.shownSessionId !== this.selectedSessionId) await this.snapshotHold.released;
    // Read pending handoff; failure = connection problem, not a continuation.
    if (this.handoffSupported && this.selectedSessionId && !this.handoff.state.ready) {
      await this.handoff.refresh().catch(() => undefined);
      if (!this.handoff.state.ready) throw new Error(translate("error.notOpen"));
    }
    if (emptyContinuation && !emptyContinuation()) throw staleContinuation();
    const record = this.handoff.state.record;
    if (
      this.handoffSupported &&
      this.selectedSessionId &&
      (!this.handoff.state.ready ||
        (record?.target.sessionId === this.selectedSessionId &&
          record.state !== "started" &&
          record.state !== "discarded" &&
          !this.handoff.state.receipt))
    )
      throw new Error(translate("error.reviewContinuation"));
    // A shown chat sends in-frame; a new chat waits (ensureSession).
    const shown = this.creating ? undefined : this.selectedSessionId;
    const sessionId = shown ?? (await this.ensureSession(sendHold));
    // No chat: sender gets the prompt back.
    if (!sessionId) throw new Error(translate("error.notOpen"));
    // A newly created chat may still await an unread handoff: place its
    // optimistic bubble and release the hold before awaiting so the first frame draws it whole.
    if (!shown && this.asksBeforeSend(promptId, steer, emptyContinuation, sessionId)) {
      this.drawSentAhead(sessionId, promptId, input, attachments, steer);
      releaseSendHold?.();
    }
    // Pastes drawn as echoed (pastedText.ts).
    const supportsAudio = takesAudio(this.summary?.agentCapabilities?.promptCapabilities, this.summary?.configOptions);
    const audible = supportsAudio ? attachments : attachments.filter((attachment) => attachment.kind !== "audio");
    // Frames, or link if no images (videoPrompt.ts).
    const sendAttachments =
      this.summary?.agentCapabilities?.promptCapabilities?.image === false ? withoutFrames(audible) : audible;
    const dropped = new Set(
      attachments.filter((attachment) => !audible.includes(attachment)).map((attachment) => attachment.id),
    );
    const options = { dropped: (id: string) => dropped.has(id) };
    // Past acpmux's budget, big image previews go as original links (promptBudget.ts);
    // row/Retry draw them as files.
    let carried = fitPromptBudget(input, sendAttachments, options, promptBudgetFor(this.socket));
    // Too large: big unsaved files upload as links on its ticket (sendUploads.ts; failure
    // fails the send), if bound to this chat (bindSendGesture); else inline.
    const bound = this.boundSendTickets.get(ownPromptId);
    this.boundSendTickets.delete(ownPromptId);
    // Only uploads wait for the ticket; others draw in-frame.
    const uploads =
      this.uploadForSend && bound?.sessionId === sessionId && bound.ticket === ticket
        ? uploadsToFit(input, sendAttachments, options, promptBudgetFor(this.socket))
        : [];
    const ticketGeneration = this.selectionGeneration;
    // A send that uploads its files first (a remote chat's big image or recording): its bubble draws
    // now, not after the upload (Leo, 2026-11-18: drag-and-drop attachments never block). The send
    // draws over it under the same row id; a failed upload takes it back (`dropAheadDrawing`).
    if (uploads.length && this.drawsBeforeUploads(ownPromptId, sessionId, steer, emptyContinuation)) {
      this.drawSentAhead(sessionId, ownPromptId, input, attachments, steer);
      releaseSendHold?.();
    }
    const boundTicket = uploads.length ? await ticket : undefined;
    // Selection moved: prompt goes back to its sender.
    if (boundTicket && (ticketGeneration !== this.selectionGeneration || this.selectedSessionId !== sessionId)) {
      throw new Error(translate("error.notOpen"));
    }
    if (uploads.length && boundTicket) {
      const sent = await this.uploadForSend!(uploads, { sessionId, promptId, ticket: boundTicket });
      if ("error" in sent) {
        throw new Error(sent.error);
      }
      // Moved during upload: prompt goes back to its sender.
      if (ticketGeneration !== this.selectionGeneration || this.selectedSessionId !== sessionId) {
        throw new Error(translate("error.notOpen"));
      }
      ticket = sent.ticket;
      const uploaded = new Map(sent.attachments.map((chip) => [chip.id, chip]));
      carried = carried.map((chip) => uploaded.get(chip.id) ?? chip);
    }
    // Frameless video: a file chip, not a tile (conversation/sentVideos.ts).
    if (carried !== audible) {
      const linked = new Map(carried.map((chip) => [chip.id, chip]));
      attachments = attachments.map((chip) => linked.get(chip.id) ?? chip);
    }
    const { blocks, inline, fileDisplay, text, pasted } = sentPromptShape(input, carried, options);
    // Own id keys the row, so the ahead bubble (`asksBeforeSend`) is reused;
    // a named id finds it via `promptRowKeys`.
    const rowId = `local-${ownPromptId}`;
    if (promptId !== ownPromptId) {
      this.promptRowKeys.delete(ownPromptId);
      this.optimisticPromptRows.delete(ownPromptId);
      this.optimisticPromptTexts.delete(ownPromptId);
    }
    const at = Date.now();
    // From Enter (actionTrace.ts).
    actionTrace.beginSend(promptId, sessionId);
    this.promptRowKeys.set(promptId, rowId);
    if (!emptyContinuation) {
      this.optimisticPromptRows.set(promptId, rowId);
      this.optimisticPromptTexts.set(promptId, text);
      // Perf send span (perfReporter.ts); skip if ahead.
      if (!this.aheadDrawn.has(ownPromptId)) acpmuxPerf.markSend(() => this.perfSendInfo(sessionId, rowId));
    }
    if (attachments.length) {
      this.optimisticPromptAttachments.set(promptId, attachments);
      if (inline) {
        this.optimisticPromptParts.set(promptId, inline.parts);
        this.optimisticPromptInputs.set(promptId, input);
      }
      // Echoed images draw from local bytes (conversation/imageEntries.ts).
      void primeSentImages(attachments);
    }
    // Behind a running turn (`isWorking`): queue row from the send, no bubble first (Leo,
    // 2026-11-05: "it "sends" at least the picture and then it shoots up into the queue").
    // Behind a compaction: transcript from the send (`afterCompaction`; Leo, 2026-11-29). A /compact
    // turn counts before its compaction is heard, as acpmux's rule does (hub/queue_after_compaction.rs):
    // the line reads Compacting from the send, and a prompt sent then drew a queue row that left at the
    // turn's end and moved the composer (snappy-bench `mid-compaction`).
    const compacting =
      this.rows.compactionRows().some((row) => row.compaction?.state === "running") || this.compactTurnRunning();
    const waits = !steer && shown === sessionId && this.workingNow() && !compacting;
    const generation = this.selectionGeneration;
    // Delivery (composer-delivery-DESIGN.md).
    const before = this.deliveries.get(promptId);
    before?.timers.forEach(clearTimeout);
    const delivery: PromptDelivery = {
      state: "sending",
      promptId,
      sessionId,
      sentAt: at,
      ...(steer ? { queued: true } : {}),
      ...(this.summary?.host ? { connection: String(this.summary.host) } : {}),
    };
    this.deliveries.set(promptId, { delivery, rowId, timers: [] });
    // Saved first; relaunch shows it unsent.
    this.keepUnsent(sessionId, { promptId, input, attachments, at });
    if (waits) {
      this.queue = [
        ...this.queue.filter((entry) => entry.id !== promptId),
        queuedEntry(
          promptId,
          text,
          false,
          true,
          attachedImages(attachments),
          undefined,
          undefined,
          queuedInlineParts(attachments, inline?.parts),
        ),
      ];
      // Queued Retry drops its bubble.
      this.rows.delete(rowId);
    }
    // A Retry draws over its failed row: a newer version, so the memoized row redraws.
    else if (!emptyContinuation)
      this.rows.set(rowId, {
        id: rowId,
        version: (this.rows.get(rowId)?.version ?? 0) + 1,
        at,
        kind: "user",
        text,
        ...(pasted.length ? { pasted } : {}),
        ...(inline ? { inlineParts: inline.parts } : {}),
        ...(attachments.length ? { images: attachedImages(attachments), retryAttachments: attachments } : {}),
        pending: true,
        delivery,
      });
    // Release a new chat's snapshot hold only once the prompt row is placed so one atomic snapshot draws both.
    releaseSendHold?.();
    // Bubble or queue row: first visible step.
    actionTrace.sendShown(promptId);
    let taken = false;
    let released = false;
    /// Releases its "Sending when ready" hold (sendWhenReady.ts) when taken or ended.
    let unhold: (() => void) | undefined;
    /// No request out between tries (sendWhenReady.ts): deadline paused.
    let heldForHost = false;
    /// Last hold's end (`Date.now()`): the deadline restarts there, after an outage.
    let heldUntil: number | undefined;
    // Workspace context goes once; never beside one in flight.
    const workspace = this.host.workspaceContext && !this.contextInFlight ? WORKSPACE_CONTEXT : undefined;
    if (workspace) this.contextInFlight = true;
    // Video speech goes beside it (composer/videoTranscript.ts). `@computer-use`/`@browser-use`
    // get a tool note (toolMentions.ts), local only: acpmux adds it itself (tool_mentions.rs).
    const tools = this.localOrigin ? toolMentionContext(toolMentionsIn(text)) : undefined;
    const context = promptContext(workspace || tools ? `${workspace ?? ""}${tools ?? ""}` : undefined, carried);
    /// The sender (the composer) lets go of the prompt.
    const release = () => {
      if (released) return;
      released = true;
      accepted?.();
    };
    const accept = (_accepted?: { steer?: unknown; state?: unknown }) => {
      this.promptAccepts.delete(promptId);
      this.promptHolds.delete(promptId);
      if (taken) return;
      taken = true;
      // acpmux has it, durably: not the host's to keep any more.
      this.forgetUnsent(promptId);
      // A send went: an earlier one's "Not sent" line is stale.
      const cleared = this.clearSendFailureNotices();
      // Taken: drop "Sending when ready" now.
      unhold?.();
      tookIt();
      if (workspace) this.host = { ...this.host, workspaceContext: undefined };
      if (this.setDelivery(promptId, { state: "delivered", acceptedAt: Date.now() }) || cleared) this.emit();
      release();
      onTaken?.();
    };
    this.promptAccepts.set(promptId, accept);
    // acpmux holds it for the link: no clock fail.
    this.promptHolds.set(promptId, () => {
      heldForHost = true;
      if (this.setDelivery(promptId, { waitingForHost: true })) this.emit();
    });
    this.sentPrompts.add(promptId);
    // Queued row drawn now, freeing the composer (lagged streams lose `queued`); context spent
    // only when taken.
    if (waits) release();
    // Silence: still sending, then failed + Retry (same id, runs once); late accepts land.
    const timers = this.deliveries.get(promptId)!.timers;
    // Local acpmux: a slow ack is usually in flight (relay journals the frame by promptId), so fail
    // after `localFailMs`, since the journal may have dropped it; elsewhere after `failMs`. Both fail
    // with Retry, same promptId, keep the slow marker; an RPC refusal fails at once. A sender still
    // holding it (`accepted`: new chat, Quick Composer, View Only) keeps it: no failed row, no copy.
    if (!emptyContinuation) {
      timers.push(
        setTimeout(() => {
          const state = this.deliveries.get(promptId)?.delivery.state;
          if (state === "sending" && this.setDelivery(promptId, { slow: true })) {
            this.emit();
            this.checkStall(sessionId);
          }
          // Taken, but its echo never came: the pane may have stopped getting the chat's events.
          else if (state === "delivered" && this.optimisticPromptRows.has(promptId)) this.checkStall(sessionId);
        }, deliveryTiming.slowMs),
      );
      const failUnanswered = () => {
        if (this.deliveries.get(promptId)?.delivery.state !== "sending") return;
        // Away acpmux: it waits, goes on return, deadline restarts (Leo,
        // 2026-11-12: "it should just automatically do stuff").
        const failAfter = this.localOrigin ? deliveryTiming.localFailMs : deliveryTiming.failMs;
        const sinceHold = heldUntil === undefined ? failAfter : Date.now() - heldUntil;
        if (heldForHost || sinceHold < failAfter) {
          this.deliveries
            .get(promptId)
            ?.timers.push(setTimeout(failUnanswered, heldForHost ? failAfter : failAfter - sinceHold));
          return;
        }
        // A holding sender keeps it: no failed row.
        if (accepted !== undefined && !released) return;
        this.queue = this.queue.filter((entry) => entry.id !== promptId);
        const shownRow = this.rows.get(rowId) ?? {
          id: rowId,
          version: 1,
          at,
          kind: "user",
          text,
          ...(pasted.length ? { pasted } : {}),
          images: attachedImages(attachments),
          retryAttachments: attachments,
          ...(inline ? { inlineParts: inline.parts } : {}),
        };
        this.rows.set(rowId, {
          ...shownRow,
          pending: false,
          failed: true,
          error: translate("prompt.delivery.noAnswer"),
          version: shownRow.version + 1,
        });
        this.deliveries.get(promptId)!.rowId = rowId;
        this.failedPrompts.set(rowId, { input, attachments, promptId });
        this.setDelivery(promptId, {
          state: "failed",
          failedAt: Date.now(),
          hop: "acpmux",
          code: "timeout",
          error: translate("prompt.delivery.noAnswer"),
        });
        this.noteUnsentFailure(promptId);
        this.resendItself(rowId);
        this.emit();
      };
      timers.push(setTimeout(failUnanswered, this.localOrigin ? deliveryTiming.localFailMs : deliveryTiming.failMs));
    }
    this.emit();
    // Without uploads it goes to its chat however late the ticket (row there, bound ticket).
    // Only uploads stage in the shown chat, so only they refuse a move (above).
    const gesture = await ticket;
    // acpmux (re)starting: same frame resent, same promptId, runs once (sendWhenReady.ts);
    // "Sending when ready" until the deadline.
    try {
      if (emptyContinuation && !emptyContinuation()) throw staleContinuation();
      const answer = await untilHostAnswers(
        () => {
          // Checked each try: Computer Use may stop. Own code, not `transport.*`: no retry.
          const hold = this.sendHold?.(sentWords(text, attachments));
          if (hold) throw Object.assign(new Error(hold), { code: COMPUTER_USE_HELD });
          if (heldForHost) heldUntil = Date.now();
          heldForHost = false;
          // Perf new-chat span (perfReporter.ts).
          acpmuxPerf.markAgent("promptSent");
          actionTrace.sendRequested(promptId);
          const traceparent = actionTrace.sendTraceparent(promptId);
          return this.request(
            "session/prompt",
            {
              sessionId,
              // Audio only to voice harnesses; moved recordings go as transcripts.
              prompt: blocks,
              _meta: {
                acpmux: {
                  promptId,
                  // Held for a down machine's link, not refused (prompt-link-wait-v1).
                  ...(this.capabilities?.has(PROMPT_LINK_WAIT_CAPABILITY) ? { waitForLink: true } : {}),
                  ...(steer ? { steer: true } : {}),
                  ...(suggestionTaken ? { promptSuggestion: "taken" } : {}),
                  ...(context ? { context } : {}),
                  ...(fileDisplay.length ? { inlineParts: fileDisplay } : {}),
                  ...promptSurfaceMeta(),
                },
                ...(gesture ? { cmuxGesture: gesture } : {}),
                // Ticket: no other _meta (R1).
                ...(traceparent && !gesture ? { traceparent } : {}),
              },
            },
            undefined,
            emptyContinuation,
          );
        },
        {
          deadlineMs: deliveryTiming.hostWaitMs,
          stop: () => taken || this.closed || this.deliveries.get(promptId)?.delivery.state !== "sending",
          waiting: () => {
            heldForHost = true;
            unhold ??= sendsHeldForHost.hold();
            if (this.setDelivery(promptId, { waitingForHost: true })) this.emit();
          },
        },
      );
      unhold?.();
      accept(
        (answer as { stopReason?: unknown } | undefined)?.stopReason === "steered" ? { state: "steered" } : undefined,
      );
      // Steer answers on `steered` or turn end.
      if (
        steer &&
        this.selectedSessionId === sessionId &&
        this.waitingSteers.some((waiting) => waiting.promptId === promptId)
      ) {
        this.landSteer(promptId);
        this.emit();
      }
      // Ran or withdrawn: drop its state.
      if (this.queue.some((entry) => entry.id === promptId))
        this.queue = this.queue.filter((entry) => entry.id !== promptId);
      this.queuedSends.delete(promptId);
    } catch (error) {
      unhold?.();
      this.promptAccepts.delete(promptId);
      this.promptHolds.delete(promptId);
      // Send now refused at dispatch answers its sender (remote acpmux sends no prompt_refused);
      // `native.*` errors aren't refusals.
      const code = (error as { code?: unknown } | null)?.code;
      if (promptId === this.awaiting && !String(code ?? "").startsWith("native.")) {
        this.dropContinuation(promptId);
        this.emit();
      }
      // Refused: next send has context.
      if (workspace && !taken) this.contextInFlight = false;
      // Queued refusal: bubble back, Retry.
      const queued = this.queuedSends.delete(promptId);
      // Only its own chat, still shown.
      const here = generation === this.selectionGeneration && this.selectedSessionId === sessionId;
      if (here && (queued || waits)) {
        this.queue = this.queue.filter((entry) => entry.id !== promptId);
        this.optimisticPromptRows.set(promptId, rowId);
        if (!this.rows.has(rowId))
          this.rows.set(rowId, {
            id: rowId,
            version: 1,
            at,
            kind: "user",
            text,
            ...(pasted.length ? { pasted } : {}),
            pending: true,
            images: attachedImages(attachments),
            retryAttachments: attachments,
            ...(inline ? { inlineParts: inline.parts } : {}),
          });
      }
      // `sendHold`: unsent too.
      const refused = (typeof code === "string" && code.startsWith("transport.")) || code === COMPUTER_USE_HELD;
      // A holding sender (`accepted`) keeps refused prompts (e.g. the trust gate, `trust_gate.rs`):
      // no bubble, kept in the composer.
      const held = !released && accepted !== undefined;
      // Local link lost: the host journal resends it next connection (lostPrompt.ts); the sender
      // waits, not "Not sent".
      if (!taken && isLostConnection(error) && this.journalsPrompts())
        Object.assign(error as object, { lostPrompt: { sessionId, promptId } satisfies LostPrompt });
      // Trust route; sender adds the re-send.
      if (here && trustCancellation === this.trustCancellation) this.routeTrustRefusal(error);
      if (held) {
        // Timeout may land; record drops the copy.
        if (!taken && code === "native.timed_out" && !lostPrompt(error))
          noteHandedBack(promptId, { text: input, attachments });
        this.rows.delete(rowId);
        this.optimisticPromptRows.delete(promptId);
        this.optimisticPromptTexts.delete(promptId);
        this.optimisticPromptAttachments.delete(promptId);
        this.optimisticPromptParts.delete(promptId);
        this.optimisticPromptInputs.delete(promptId);
        this.deliveries.get(promptId)?.timers.forEach(clearTimeout);
        this.deliveries.delete(promptId);
        // Composer keeps it as draft: no row.
        this.forgetUnsent(promptId);
        // In the composer: Enter resends. A refusal lacking a real key/click (dictation autoSend)
        // says so, not pick wording (cx-w2p8r). Silent for a host-resent lost prompt or a given-up
        // service wait (sendFailure.ts heldSendNotice).
        const line =
          held && !isTrustRefusal(error) && !lostPrompt(error)
            ? code === "transport.gesture_required"
              ? translate("prompt.notSentAgain")
              : heldSendNotice(error, sendAttachments)
            : undefined;
        if (line) {
          this.sendFailureNotices.add(this.notice(line));
          if (error && typeof error === "object") Object.assign(error, { sendNoticed: true });
        } else this.emit();
        throw error;
      }
      const refusedAtTurn = queued && !String(code ?? "").startsWith("native.");
      // Connection gone before acpmux took it (`rejectPending`): rows go too, so sender gets it back.
      if (!taken && (this.closed || code === "native.timed_out")) {
        if (!lostPrompt(error)) noteHandedBack(promptId, { text: input, attachments });
        // A lost prompt stays in the host store while its sender awaits the next connection
        // (lostPrompt.ts keepLostPrompt; released via `forgetUnsentPrompt`). Others: back to composer.
        if (!lostPrompt(error)) this.forgetUnsent(promptId);
        this.rows.delete(rowId);
        this.failedPrompts.delete(rowId);
        this.optimisticPromptRows.delete(promptId);
        this.optimisticPromptTexts.delete(promptId);
        this.optimisticPromptAttachments.delete(promptId);
        this.optimisticPromptParts.delete(promptId);
        this.optimisticPromptInputs.delete(promptId);
        this.deliveries.get(promptId)?.timers.forEach(clearTimeout);
        this.deliveries.delete(promptId);
        this.emit(refused ? undefined : "failed");
        throw error;
      }
      const row = this.rows.get(rowId);
      if (row && taken && !refusedAtTurn) {
        // Already echoed: its row stays; a later transport error mustn't make it a failed retry.
        this.deliveries.get(promptId)?.timers.forEach(clearTimeout);
        this.deliveries.delete(promptId);
        if (error && typeof error === "object") Object.assign(error, { taken: true });
      } else if (row) {
        // New object (rows memo on identity/version); one plain reason (sendFailure.ts), raw in Details.
        const reason = (error as { reason?: unknown } | null)?.reason;
        this.rows.set(rowId, {
          ...row,
          pending: false,
          failed: true,
          error: failedSendText(error, this.retriedPrompts.has(promptId), sendAttachments),
          version: row.version + 1,
        });
        this.failedPrompts.set(rowId, { input, attachments, promptId });
        this.setDelivery(promptId, {
          state: "failed",
          failedAt: Date.now(),
          hop: deliveryHop(typeof code === "string" ? code : undefined, taken),
          ...(typeof code === "string" ? { code } : {}),
          ...(typeof reason === "string" ? { reason } : {}),
          error: error instanceof Error ? error.message : errorMessage(error),
        });
        // Stays on disk: survives relaunch with Retry.
        this.noteUnsentFailure(promptId);
        this.resendItself(rowId);
        // Stays as this failed row: nothing back to composer; Trust re-sends this row. One that
        // resends itself is on its way (`resending`): a question card's answer reads sent, not
        // "Not sent. Send it again." (turnActions.ts answerThrough).
        if (error && typeof error === "object")
          Object.assign(error, { failedRow: rowId, resending: this.selfResends.has(rowId) });
      } else {
        this.deliveries.get(promptId)?.timers.forEach(clearTimeout);
        this.deliveries.delete(promptId);
        // Echoed by acpmux: later errors are the transcript's; never back to the composer (would run
        // twice). A queued prompt refused at its turn never ran: still the sender's.
        if (taken && !refusedAtTurn && error && typeof error === "object") Object.assign(error, { taken: true });
      }
      this.optimisticPromptRows.delete(promptId);
      this.optimisticPromptTexts.delete(promptId);
      this.optimisticPromptAttachments.delete(promptId);
      this.optimisticPromptParts.delete(promptId);
      this.optimisticPromptInputs.delete(promptId);
      // Frame refused; link fine.
      this.emit(refused ? undefined : "failed");
      throw error;
    }
    return sessionId;
  }

  /// Moves delivery forward only (timeouts take late accepts) and redraws; false if unchanged.
  private setDelivery(promptId: string, patch: Partial<PromptDelivery>, rowId?: string): boolean {
    const entry = this.deliveries.get(promptId);
    if (!entry) return false;
    const { delivery } = entry;
    // A no-answer failure (deadline or `failLostPrompt`) yields to acpmux's late acceptance.
    const timedOut =
      delivery.state === "failed" && (delivery.code === "timeout" || delivery.code === "native.timed_out");
    if (patch.state && patch.state !== "failed") {
      if (delivery.state === "failed" && !timedOut) return false;
      if (!timedOut && DELIVERY_RANK[patch.state] < DELIVERY_RANK[delivery.state]) return false;
    }
    if (patch.state === "failed" && delivery.state === "failed" && !timedOut) return false;
    const next: PromptDelivery = { ...delivery, ...patch };
    if (next.state !== "failed") {
      delete next.hop;
      delete next.code;
      delete next.reason;
      delete next.error;
      delete next.failedAt;
    }
    if (next.state !== "sending") {
      delete next.slow;
      delete next.waitingForHost;
    }
    entry.delivery = next;
    if (rowId) entry.rowId = rowId;
    if (next.state !== "sending" && next.state !== "failed") {
      entry.timers.forEach(clearTimeout);
      entry.timers = [];
    }
    const recovered = timedOut && next.state !== "failed";
    if (recovered) this.failedPrompts.delete(entry.rowId);
    const row = this.rows.get(entry.rowId);
    if (row) {
      this.rows.set(entry.rowId, {
        ...row,
        delivery: next,
        ...(recovered ? { failed: false, error: undefined, pending: next.state === "sending" } : {}),
        version: row.version + 1,
      });
    }
    if (this.queue.some((queued) => queued.id === promptId && Boolean(queued.sending) !== (next.state === "sending")))
      this.queue = this.queue.map((queued) =>
        queued.id === promptId
          ? withSystem(
              queuedEntry(
                queued.id,
                queued.prompt,
                queued.next === true,
                next.state === "sending",
                queued.images,
                queued.message,
                queued.author,
                queued.inlineParts,
                queued.retry,
                queued,
                queued.inbox,
              ),
              queued.system,
            )
          : queued,
      );
    return true;
  }
  /// The delivery of prompt row `rowId`, for its Details.
  promptDelivery(rowId: string): PromptDelivery | undefined {
    return this.rows.get(rowId)?.delivery;
  }

  /// Retry: bubble goes, prompt resent under its id (acpmux runs an id once). No `resend`: the
  /// host refuses it from the page (#22881) and marks it itself, for daemon restarts.
  /// `ticket`: a trust refusal's kept gesture (heldPrompt.ts).
  async retryPrompt(rowId: string, ticket?: string): Promise<string | undefined> {
    const failed = this.failedPrompts.get(rowId);
    if (!failed) return undefined;
    this.failedPrompts.delete(rowId);
    // Id: resend over its row; none: new row.
    if (!failed.promptId) {
      this.rows.delete(rowId);
      this.emit();
    }
    // Re-refused: "Still not sent" (hq#2569 item 5).
    const promptId = failed.promptId ?? crypto.randomUUID();
    this.retriedPrompts.add(promptId);
    try {
      return await this.send(failed.input, failed.attachments, promptId, undefined, ticket);
    } finally {
      this.retriedPrompts.delete(promptId);
    }
  }
  /// Retry a same-cause run (sendFailure.ts) as one `session/prompt` (one click, one gesture):
  /// texts in order, attachments merged, over `anchor`'s row and id (heldPrompt.ts); others go.
  async retryPrompts(rowIds: readonly string[], ticket?: string, anchor?: string): Promise<string | undefined> {
    // Too large stays failed on every Retry until Edit removes an attachment.
    const run = rowIds.filter((id) => this.failedPrompts.has(id) && retryHelps(sendCause(this.rows.get(id)?.delivery)));
    const kept = anchor && run.includes(anchor) ? anchor : run[run.length - 1];
    if (!kept) return undefined;
    if (run.length > 1) {
      const failed = run.map((id) => this.failedPrompts.get(id)!);
      const into = this.failedPrompts.get(kept)!;
      for (const id of run) if (id !== kept) this.dropFailedPrompt(id, this.failedPrompts.get(id)?.promptId);
      this.failedPrompts.set(kept, {
        input: failed.map((prompt) => prompt.input).join("\n\n"),
        attachments: failed
          .flatMap((prompt) => prompt.attachments)
          .filter((attachment, index, all) => all.findIndex((other) => other.id === attachment.id) === index),
        ...(into.promptId ? { promptId: into.promptId } : {}),
      });
    }
    return this.retryPrompt(kept, ticket);
  }
  /// Failed rows' contents, for Trust replay.
  failedPromptCopies(rowIds: readonly string[]): FailedPromptCopy[] {
    return rowIds.flatMap((rowId) => {
      const failed = this.failedPrompts.get(rowId);
      return failed ? [{ rowId, ...failed }] : [];
    });
  }
  /// Restores switch-cleared failures for Trust replay, once each; removed/edited stay gone.
  restoreFailedPrompts(copies: readonly FailedPromptCopy[]): void {
    for (const { rowId, ...failed } of copies)
      if (!this.failedPrompts.has(rowId) && this.clearedBySwitch.delete(rowId)) this.failedPrompts.set(rowId, failed);
  }
  /// Edit: row goes, contents back to composer.
  takeFailedPrompt(rowId: string): { input: string; attachments: ComposerAttachment[] } | undefined {
    // Edit, even on a held switch: no replay.
    this.clearedBySwitch.delete(rowId);
    const failed = this.failedPrompts.get(rowId);
    if (!failed) return undefined;
    this.dropFailedPrompt(rowId, failed.promptId);
    return { input: failed.input, attachments: failed.attachments };
  }
  /// Host store (unsentPrompts.ts); restores now.
  setUnsentPromptStore(store: UnsentPromptStore | undefined): void {
    this.unsentStore = store;
    void this.restoreUnsentPrompts();
  }
  /// Stores `record` (replacing older ones).
  private keepUnsent(sessionId: string, record: UnsentPromptRecord): void {
    this.unsentKept.set(record.promptId, { sessionId, record });
    void this.unsentStore?.put(sessionId, record).catch(() => undefined);
  }
  /// Keeps why it failed, for the relaunched row.
  private noteUnsentFailure(promptId: string): void {
    const kept = this.unsentKept.get(promptId);
    const entry = this.deliveries.get(promptId);
    if (!kept || !entry || entry.delivery.state !== "failed") return;
    const { hop, code, reason, error, failedAt } = entry.delivery;
    const shown = this.rows.get(entry.rowId)?.error;
    this.keepUnsent(kept.sessionId, {
      ...kept.record,
      ...(shown ? { error: shown } : {}),
      failure: {
        ...(hop ? { hop } : {}),
        ...(code ? { code } : {}),
        ...(reason ? { reason } : {}),
        ...(error ? { error } : {}),
        ...(failedAt ? { failedAt } : {}),
      },
    });
  }
  /// Removes from host store: sent, removed or edited.
  private forgetUnsent(promptId: string): void {
    this.restoredUnsent.delete(promptId);
    const kept = this.unsentKept.get(promptId);
    if (!kept) return;
    this.unsentKept.delete(promptId);
    void this.unsentStore?.remove(kept.sessionId, promptId).catch(() => undefined);
  }
  /// Whether stored: reshown, it drops once acpmux has it, else Not sent (`leftForStore`).
  keepsUnsentPrompt(promptId: string): boolean {
    return this.unsentStore !== undefined && this.unsentKept.has(promptId);
  }
  /// Lost prompt's sender (App.tsx, keepLostPrompt) is done: it showed, or is in the composer.
  forgetUnsentPrompt(promptId: string): void {
    this.forgetUnsent(promptId);
  }
  /// acpmux recorded it (echo or `queued`): off disk, and its relaunch Not sent row goes.
  private unsentTaken(promptId: string): void {
    promptRecorded(promptId);
    if (!this.unsentKept.has(promptId)) return;
    const rowId = `local-${promptId}`;
    if (this.failedPrompts.has(rowId) && this.deliveries.get(promptId)?.delivery.state === "failed") {
      this.failedPrompts.delete(rowId);
      this.rows.delete(rowId);
      this.optimisticPromptRows.delete(promptId);
      this.deliveries.delete(promptId);
    }
    this.forgetUnsent(promptId);
  }
  /// Stored unsent prompts redraw as Not sent (Retry/Edit/Remove) after any relaunch; recorded
  /// ones go, sending ones are left.
  private async restoreUnsentPrompts(): Promise<void> {
    const store = this.unsentStore;
    const sessionId = this.selectedSessionId;
    if (!store || !sessionId) return;
    const generation = this.selectionGeneration;
    // The journal resends once after a connection's first frame; only that chat waits, later
    // ones already show it.
    const onConnect = !this.unsentRestoredOnce && this.journalsPrompts();
    this.unsentRestoredOnce = true;
    const records = await store.read(sessionId).catch(() => [] as UnsentPromptRecord[]);
    if (!records.length || this.selectedSessionId !== sessionId || this.selectionGeneration !== generation) return;
    const echoed = new Set<string>();
    for (const row of this.rows.values()) if (row.promptId) echoed.add(row.promptId);
    let drew = false;
    for (const record of records) {
      const { promptId } = record;
      // acpmux already has it.
      if (this.promptsShown.has(promptId) || echoed.has(promptId) || this.showsPrompt(sessionId, promptId)) {
        this.unsentKept.delete(promptId);
        void store.remove(sessionId, promptId).catch(() => undefined);
        continue;
      }
      // Offline send (offlineSends.ts): pane's queue sends it.
      if (record.queued) continue;
      if (!this.unsentKept.has(promptId)) this.unsentKept.set(promptId, { sessionId, record });
      const rowId = `local-${promptId}`;
      if (this.rows.has(rowId) || this.deliveries.has(promptId)) continue;
      drew = true;
      this.drawUnsentRow(sessionId, record);
      if (onConnect && unanswered(record)) this.awaitHostResend(sessionId, record);
    }
    if (drew) this.emit();
  }
  /// No answer (link lost, app quit, silence): the host journal resends it next connection under
  /// its promptId (Swift `AgentPanePromptRelay.resend`); "Not sent" + Retry
  /// only if no record comes (Leo, 2026-11-24: post-update chats stuck "Not sent" until Retry).
  /// Refused prompts never come here (`unanswered`).
  private awaitHostResend(sessionId: string, record: UnsentPromptRecord): void {
    const { promptId, input, attachments } = record;
    void this.awaitResent(sessionId, promptId, deliveryTiming.resendShowMs, { input, attachments }).then((shown) => {
      if (shown || this.closed || this.selectedSessionId !== sessionId) return;
      const entry = this.deliveries.get(promptId);
      const row = entry ? this.rows.get(entry.rowId) : undefined;
      // Taken or retried/edited/removed: not ours.
      if (!entry || !row || entry.delivery.state !== "sending" || !this.unsentKept.has(promptId)) return;
      this.optimisticPromptTexts.delete(promptId);
      this.optimisticPromptInputs.delete(promptId);
      this.optimisticPromptAttachments.delete(promptId);
      this.optimisticPromptParts.delete(promptId);
      // Refused for good: row, relaunch record show acpmux's words + Retry (sendFailure.ts).
      const refused = this.resendRefusals.get(promptId);
      this.resendRefusals.delete(promptId);
      if (refused) {
        const kept = this.unsentKept.get(promptId)!.record;
        const error = resendRefusalError(refused);
        this.keepUnsent(sessionId, {
          ...kept,
          error: failedSendText(error, false, attachments),
          failure: {
            hop: "acpmux",
            failedAt: Date.now(),
            ...(refused.code ? { code: refused.code } : {}),
            ...(refused.reason ? { reason: refused.reason } : {}),
            error: error.message,
          },
        });
      }
      this.drawUnsentRow(sessionId, this.unsentKept.get(promptId)!.record);
      // Bump version: rows are memoized on it.
      const failed = this.rows.get(entry.rowId);
      if (failed) this.rows.set(entry.rowId, { ...failed, version: row.version + 1 });
      this.emit();
    });
  }
  /// Kept prompt as Not sent; pre-relaunch sends time out so a late echo takes it
  /// (`setDelivery`, `unsentTaken`).
  private drawUnsentRow(sessionId: string, record: UnsentPromptRecord): void {
    const { promptId, input, attachments, at } = record;
    const rowId = `local-${promptId}`;
    const { inline, text, pasted } = sentPromptShape(input, attachments, { dropped: () => false });
    const failure = record.failure ?? {};
    // In flight at quit: plain "Not sent" + Retry (sendFailure.ts host-away); refusals keep words.
    const error = record.error ?? translate("prompt.failure.hostAway");
    const delivery: PromptDelivery = {
      state: "failed",
      promptId,
      sessionId,
      sentAt: at,
      failedAt: failure.failedAt ?? at,
      hop: failure.hop ?? "connection",
      code: failure.code ?? "native.timed_out",
      ...(failure.reason ? { reason: failure.reason } : {}),
      ...(failure.error ? { error: failure.error } : {}),
    };
    this.restoredUnsent.add(promptId);
    this.promptRowKeys.set(promptId, rowId);
    this.optimisticPromptRows.set(promptId, rowId);
    this.deliveries.set(promptId, { delivery, rowId, timers: [] });
    this.failedPrompts.set(rowId, { input, attachments, promptId });
    this.rows.set(rowId, {
      id: rowId,
      version: 1,
      at,
      kind: "user",
      text,
      ...(pasted.length ? { pasted } : {}),
      ...(inline ? { inlineParts: inline.parts } : {}),
      ...(attachments.length ? { images: attachedImages(attachments), retryAttachments: attachments } : {}),
      pending: false,
      failed: true,
      error,
      delivery,
    });
    this.resendItself(rowId);
  }
  /// Self-healing failures (sendFailure.ts `sendRetriesItself`) resend under the same prompt id,
  /// which acpmux runs once (Leo, 2026-11-24: "i dont ever want to see these, it should just fix itself automtically").
  /// Backoff 1 s doubling to 30 s, never giving up. Sends only while its chat is selected; else
  /// waits for ``restoreUnsentPrompts``. Remove or a lasting refusal ends it.
  private resendItself(rowId: string): void {
    const row = this.rows.get(rowId);
    if (this.closed || !this.failedPrompts.has(rowId) || row?.kind !== "user" || !row.failed) return;
    if (!sendRetriesItself(row.delivery)) return;
    const entry = this.selfResends.get(rowId) ?? { delay: SELF_RESEND_FIRST_MS };
    if (entry.timer !== undefined) return;
    this.selfResends.set(rowId, entry);
    entry.timer = setTimeout(() => {
      entry.timer = undefined;
      const now = this.rows.get(rowId);
      if (this.closed || !this.failedPrompts.has(rowId) || now?.kind !== "user" || !now.failed) {
        this.selfResends.delete(rowId);
        return;
      }
      entry.delay = Math.min(entry.delay * 2, SELF_RESEND_MAX_MS);
      if (this.creating || now.delivery?.sessionId !== this.selectedSessionId) {
        this.resendItself(rowId);
        return;
      }
      void this.retryPrompt(rowId)
        .catch(() => undefined)
        .then(() => {
          // Landed: reset backoff.
          if (!this.rows.get(rowId)?.failed) this.selfResends.delete(rowId);
        });
    }, entry.delay);
  }
  /// Remove on a prompt that was not sent: its row goes.
  removeFailedPrompt(rowId: string): void {
    // Remove (even on held snapshot): no replay.
    this.clearedBySwitch.delete(rowId);
    const failed = this.failedPrompts.get(rowId);
    if (failed) this.dropFailedPrompt(rowId, failed.promptId);
  }
  private dropFailedPrompt(rowId: string, promptId: string | undefined): void {
    this.failedPrompts.delete(rowId);
    clearTimeout(this.selfResends.get(rowId)?.timer);
    this.selfResends.delete(rowId);
    this.rows.delete(rowId);
    // Remove/Edit/Retry-merge: off disk; else only a take.
    if (promptId) this.forgetUnsent(promptId);
    if (promptId) {
      this.deliveries.get(promptId)?.timers.forEach(clearTimeout);
      this.deliveries.delete(promptId);
    }
    this.emit();
  }
  async resendPrompt(rowId: string, text: string): Promise<{ input: string; attachments: ComposerAttachment[] }> {
    const failed = this.failedPrompts.get(rowId);
    if (failed) return { input: failed.input, attachments: failed.attachments };
    const row = this.rows.get(rowId);
    const sent = this.retryInputs.get(rowId);
    const kept = this.retryAttachments.get(rowId);
    if (kept && sent === undefined) return { input: text, attachments: resentAttachments(kept) };
    if (sent !== undefined && kept && hasInlineMarks(sent, kept)) {
      if (text === (row?.resend ?? row?.text)) return { input: sent, attachments: kept };
      return {
        input: carryInline(sent, text, kept),
        attachments: kept.filter((a) => a.kind !== "pasted" && a.kind !== "text"),
      };
    }
    if (row?.inlineParts?.length) return restoreInline(row, text, (id) => this.promptImageData(id));
    return { input: text, attachments: await this.promptAttachments(rowId) };
  }
  /// Resend attachments for `rowId` (Retry, Edit): this page's, else images read from acpmux.
  async promptAttachments(rowId: string): Promise<ComposerAttachment[]> {
    // The echo text holds pastes: no chips.
    const kept = this.retryAttachments.get(rowId);
    if (kept?.length) return resentAttachments(kept);
    const images = this.rows.get(rowId)?.images ?? [];
    const read = await Promise.all(
      images.map(async (image, index): Promise<ComposerAttachment> => {
        const data = await this.promptImageData(image.id);
        // An unreadable image fails the resend (as restoreInline): never sent without it.
        if (!data) throw new Error(translate("attachment.unavailable", { name: image.name ?? image.id }));
        return {
          id: `sent-${image.id}`,
          kind: "image",
          name: image.name ?? `image-${index + 1}`,
          mimeType: data.mimeType,
          size: Math.floor((data.data.length * 3) / 4),
          data: data.data,
          ...(image.source ? { source: image.source } : {}),
        };
      }),
    );
    return read;
  }
  /// Image `id` as a data URL, cached per id; undefined when acpmux lacks it. Other failures
  /// throw so the bubble retries (imageEntries.ts loadSentImage).
  async promptImage(id: string): Promise<string | undefined> {
    const shown = this.promptImageUrls.get(id);
    if (shown) return shown;
    const data = await this.readPromptImage(id);
    const url = data && `data:${data.mimeType};base64,${data.data}`;
    if (url) this.promptImageUrls.set(id, url);
    return url;
  }
  private readonly promptImageUrls = new Map<string, string>();
  /// Resend bytes, retried once; else undefined.
  private async promptImageData(id: string): Promise<{ mimeType: string; data: string } | undefined> {
    try {
      return await withAttachmentRetries(() => this.readPromptImage(id));
    } catch {
      return undefined;
    }
  }
  /// Undefined on not found or a bad id; throws otherwise.
  private async readPromptImage(id: string): Promise<{ mimeType: string; data: string } | undefined> {
    const sessionId = this.selectedSession;
    // l10n-allow: no chat yet (reconnect, switch); retry.
    if (!sessionId) throw new Error("no_session");
    try {
      const reply = await this.request("_acpmux/attachment", { sessionId, id });
      // acpmux errors on a missing image, so no bytes means retry, not gone.
      // l10n-allow: internal code.
      if (typeof reply?.data !== "string") throw new Error("attachment_reply_without_data");
      return { mimeType: typeof reply.mimeType === "string" ? reply.mimeType : "image/png", data: reply.data };
    } catch (error) {
      if (error instanceof AcpmuxRpcError && !refusedByHost(error) && ATTACHMENT_GONE.has(error.code)) return undefined;
      throw error;
    }
  }
  /// Turn `turnId`'s before/after page shots (`_acpmux/turn_shots`), or undefined when none.
  async turnShots(turnId: string): Promise<TurnShotPair | undefined> {
    const sessionId = this.selectedSession;
    if (!sessionId || this.capabilities?.has(TURN_SHOTS_CAPABILITY) !== true) return undefined;
    // `pending` (acpmux waited 30 s): retry twice more; then throw so the cache keeps only definites.
    for (let attempt = 0; attempt < 3; attempt += 1) {
      const reply = await this.request("_acpmux/turn_shots", { sessionId, turnId });
      if (objectValue(reply)?.pending !== true) return readTurnShots(reply);
    }
    // l10n-allow: TurnShotCache retry.
    throw new Error("turn pictures still being taken");
  }
  /// `turn-frames-v1`.
  get servesTurnFrames(): boolean {
    return this.capabilities?.has(TURN_FRAMES_CAPABILITY) === true;
  }
  /// `_acpmux/turn_frames` (liveFrames/turnFrames.ts), oldest first; throws.
  async turnFrames(turnId: string): Promise<TurnFrame[]> {
    const sessionId = this.selectedSession;
    if (!sessionId || !this.servesTurnFrames) return [];
    return readFrames(await this.request(TURN_FRAMES_METHOD, turnFramesParams(sessionId, turnId)));
  }
  /// Full picture; undefined when absent.
  async turnFrameFull(turnId: string, index: number): Promise<string | undefined> {
    const sessionId = this.selectedSession;
    if (!sessionId || !this.servesTurnFrames) return undefined;
    const reply = await this.request(TURN_FRAMES_METHOD, frameFullParams(sessionId, turnId, index));
    const raw = (reply as { frames?: { index?: unknown; full?: unknown }[] } | undefined)?.frames?.find(
      (frame) => frame?.index === index,
    );
    return pictureOf(raw?.full);
  }
  /// Newest frame after `sinceSeq`.
  async latestFrame(sinceSeq: number): Promise<{ frame?: TurnFrame; seq: number }> {
    const sessionId = this.selectedSession;
    if (!sessionId || !this.servesTurnFrames) return { seq: sinceSeq };
    return readLatest(await this.request(TURN_FRAMES_METHOD, latestFrameParams(sessionId, sinceSeq)), sinceSeq);
  }
  /// Wrap-up Try it on/Keep/Revert (`_acpmux/customize_run`, `cmux customize`); else `{ok: false}`.
  get servesCustomizeRun(): boolean {
    return this.capabilities?.has(CUSTOMIZE_RUN_CAPABILITY) === true;
  }
  async customizeRun(run: CustomizeRun | ShareRun): Promise<RunResult> {
    if (this.capabilities?.has(CUSTOMIZE_RUN_CAPABILITY) !== true) return { ok: false, output: "" };
    // Gesture ticket (policy.json `gesture_rules`): page scripts can't start runs.
    const ticket = await postNative<{ ticket?: string }>("transport.gesture", {
      intent: { method: "_acpmux/customize_run", params: { run } },
    }).then(
      (reply) => reply?.ticket,
      () => undefined,
    );
    const reply = objectValue(await this.request("_acpmux/customize_run", { run, ...gestureMeta(ticket) }));
    const output = typeof reply?.output === "string" ? reply.output : "";
    // Share: line (customize_run.rs).
    return typeof reply?.line === "string"
      ? { ok: reply?.ok === true, output, line: reply.line }
      : { ok: reply?.ok === true, output };
  }
  async continueIn(harness: string): Promise<string | undefined> {
    if (!this.handoffSupported || this.turnOpen || this.summaryRuns(this.summary) || this.queue.length > 0) return;
    const generation = this.selectionGeneration;
    const record = await this.handoff.prepare(harness);
    if (!record || generation !== this.selectionGeneration) return;
    return this.select(record.target.sessionId);
  }
  saveHandoff(review: HandoffReviewInput) {
    return this.handoff.save(review);
  }
  startHandoff(review: HandoffReviewInput) {
    return this.handoff.start(review);
  }
  async discardHandoff(): Promise<string | undefined> {
    const generation = this.selectionGeneration;
    const record = await this.handoff.discard();
    if (!record || generation !== this.selectionGeneration) return;
    return this.select(record.source.sessionId);
  }
  refreshHandoff() {
    return this.handoff.refresh();
  }
  async cancel(): Promise<void> {
    if (!this.browserMaySend()) throw browserDeviceError();
    const sessionId = this.actingSessionId;
    if (!sessionId) return;
    const socket = this.socket;
    if (this.closed || socket?.readyState !== WebSocket.OPEN)
      throw Object.assign(new Error(translate("error.notOpen")), {
        code: "native.not_connected",
        origin: "native",
      });
    // Dedupe on loaded chat (shown may be held).
    if (sessionId === this.selectedSessionId && this.stopAffectsRunningTurn()) return;
    // A notification: sent ≠ turn ended.
    const text = JSON.stringify({
      jsonrpc: "2.0",
      method: "session/cancel",
      params: { sessionId },
    });
    this.wire.sent(text, "session/cancel");
    socket.send(text);
    // Held switch: Stop hits the drawn chat. Record only on send success, for that chat.
    if (sessionId === this.selectedSessionId) {
      this.interrupting = undefined;
      this.stopAfterSeq = this.lastSeq;
      this.stopSuperseded = false;
      this.stopOpenerSeen = false;
      this.stoppingAfterSeq = this.lastSeq;
      this.stoppedTurnOpener = this.turnOpen ? undefined : "pending";
      let opener: EventRecord | undefined;
      if (this.turnOpen) {
        for (let index = this.events.length - 1; index >= 0; index--) {
          const event = this.events[index]!;
          if (event.kind === "turn_started" || event.kind === "user_message") {
            opener = event;
            break;
          }
        }
      }
      const turnId = opener?.msg?.turnId ?? this.summary?.turn?.turnId;
      this.stopTurnId = this.runningTurnId ?? (typeof turnId === "string" && turnId ? turnId : undefined);
      this.stoppedTurnId = this.stopTurnId;
      // acpmux recancels at 10 s, ends at 15 s; still stopping, `checkStall` checks.
      if (this.stopStallTimer !== undefined) clearTimeout(this.stopStallTimer);
      this.stopStallOwed = undefined;
      this.stopStallTimer = setTimeout(() => {
        this.stopStallTimer = undefined;
        if (this.stoppingAfterSeq === undefined || !this.workingNow()) return;
        if (pageShown()) this.checkStopStall(sessionId);
        else this.stopStallOwed = sessionId;
      }, stallTiming.stopMs);
      this.emit();
    }
  }
  /// Owner's Approve/Decline (`_acpmux/queue_approve`/`queue_decline`) of a waiting guest prompt
  /// (conversation/QueuedMessageCard.tsx); rejects on refusal.
  /// Recover the full prompt when its record predates the attached transcript page. A live record
  /// wins. For guest approvals, the read must also carry the current revision.
  // In-flight requests coalesce. A failed read can retry on a later listing without
  // asking on every streamed change when the daemon is unavailable.
  private queueTextReads = new Map<string, number>();
  private fetchQueueText(): void {
    const sessionId = this.selectedSessionId;
    const generation = this.selectionGeneration;
    if (!sessionId || !this.queueGet) return;
    const wanted = [
      ...this.queue.filter((entry) => entry.awaitingOwner && entry.updating),
      ...ownQueue(this.queue).filter((entry) => entry.previewOnly),
    ];
    const current = () => generation === this.selectionGeneration && this.selectedSessionId === sessionId;
    for (const entry of wanted) {
      const key = JSON.stringify([generation, entry.id, entry.turnId, entry.listedRevision, entry.prompt]);
      if ((this.queueTextReads.get(key) ?? 0) > Date.now()) continue;
      this.queueTextReads.set(key, Infinity);
      void this.request("_acpmux/queue_get", { sessionId, promptId: entry.id })
        .then((record: Record<string, any> | undefined) => {
          if (!current() || !record) return;
          if (entry.awaitingOwner) this.installHeldRecord(entry.id, record);
          else this.installQueueText(entry, record);
        })
        .catch(() => undefined)
        .finally(() => {
          if (!current()) return;
          const incomplete = this.queue.some(
            (row) => row.id === entry.id && row.prompt === entry.prompt && (row.previewOnly || row.updating),
          );
          if (incomplete) this.queueTextReads.set(key, Date.now() + 1000);
          else this.queueTextReads.delete(key);
        });
    }
  }
  private installQueueText(listed: QueuedPrompt, record: Record<string, any>): void {
    if (typeof record.text !== "string" || record.awaitingOwner === true || record.promptId !== listed.id) return;
    const index = this.queue.findIndex(
      (entry) => entry.id === listed.id && entry.previewOnly && entry.prompt === listed.prompt && !entry.awaitingOwner,
    );
    if (index < 0) return;
    const { previewOnly: _previewOnly, ...entry } = this.queue[index]!;
    const inlineParts = recordedPromptParts(record, entry.inlineParts);
    const queue = this.queue.slice();
    queue[index] = {
      ...entry,
      prompt: record.text,
      ...(inlineParts ? { inlineParts } : {}),
    };
    this.queue = queue;
    this.emit();
  }
  /// Installs a `queue_get` record (text, images, parts, revision) unless the pane's is as new.
  private installHeldRecord(promptId: string, msg: Record<string, any>): void {
    let changed = false;
    this.queue = this.queue.map((entry) => {
      const revision = msg.revision;
      if (entry.id !== promptId || !entry.awaitingOwner || typeof revision !== "number") return entry;
      if (msg.awaitingOwner === false) return entry;
      if (entry.revision !== undefined && revision <= entry.revision) return entry;
      changed = true;
      const { updating: _updating, images: _images, inlineParts: _parts, ...rest } = entry;
      const images = recordImages(msg);
      const parts = recordedPromptParts(msg, undefined);
      const hold = holdOf(msg, entry);
      return {
        ...rest,
        prompt: String(msg.text ?? entry.prompt),
        ...(images.length ? { images } : {}),
        ...(parts?.length ? { inlineParts: parts } : {}),
        revision,
        ...(hold.listedRevision !== undefined ? { listedRevision: hold.listedRevision } : {}),
        ...(hold.turnId ? { turnId: hold.turnId } : {}),
        ...(hold.updating ? { updating: true } : {}),
      };
    });
    if (changed) this.emit();
  }
  /// Approves the drawn revision; later edits refuse (`queue.stale`).
  answerHeld(promptId: string, approve: boolean, revision = 0): Promise<unknown> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return Promise.reject(new Error(translate("error.notOpen")));
    if (!approve) return this.request("_acpmux/queue_decline", { sessionId, promptId });
    // Approve the seen `turnId` + revision.
    const turnId = this.queue.find((entry) => entry.id === promptId)?.turnId;
    if (!turnId) return Promise.reject(new Error(translate("error.notOpen")));
    return this.request("_acpmux/queue_approve", { sessionId, promptId, turnId, revision });
  }
  /// Initialize feature `queueApproval`.
  private queueApproval = false;
  /// `_acpmux/queue_get` (feature `queueGet`).
  private queueGet = false;
  /// `queue_declined` row, from its queue entry.
  private declinedRow(event: EventRecord): void {
    const promptId = String(event.msg?.promptId ?? "");
    const entry = this.queue.find((each) => each.id === promptId);
    const text = entry?.prompt ?? (typeof event.msg?.text === "string" ? event.msg.text : "");
    if (!promptId || !entry?.author) return;
    this.rows.set(`declined-${promptId}`, {
      id: `declined-${promptId}`,
      version: 1,
      at: event.at,
      kind: QUEUED_MESSAGE,
      text,
      incoming: { kind: "message", message: { name: entry.author.name, text, raw: text, fromPerson: true } },
      queuedMessage: { promptId, person: entry.author, declined: true },
      untyped: true,
    });
  }
  /// `removed` is false once it started.
  async removeQueued(promptId: string): Promise<{ removed: boolean }> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return { removed: false };
    return this.request("_acpmux/queue_remove", { sessionId, promptId });
  }
  /// Resume pair `peer` (hub/agent_pairs.rs); `agent_pair_resumed` ends it.
  resumeAgentPair(peer: string): Promise<{ resumed?: number; delivered?: number }> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return Promise.reject(new Error(translate("error.notOpen")));
    return this.request("_acpmux/agent_pair_resume", { sessionId, peerSessionId: peer });
  }
  /// Take over/Hand back (hub/agent_hold.rs): holds manager messages, then delivers.
  agentHold(held: boolean): Promise<{ held?: boolean; delivered?: number }> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return Promise.reject(new Error(translate("error.notOpen")));
    return this.request("_acpmux/agent_hold", { sessionId, held });
  }
  /// Tag the chat `archived` (lists hide it) or untag it, on the page's connection (cx-jlzsf).
  /// Resolves the chat acted on.
  async archive(archived: boolean): Promise<string> {
    const sessionId = this.actingSessionId;
    if (!sessionId) throw new Error(translate("error.notOpen"));
    await this.request("_acpmux/archive", { sessionId, archived });
    return sessionId;
  }
  /// Settle Undo/Settled shelf: Unarchive by id, dropping `settled` (hub/auto_settle.rs).
  /// Pane-scoped only (`sessionScoped`).
  async unsettle(sessionId: string): Promise<void> {
    await this.request("_acpmux/archive", { sessionId, archived: false });
  }
  /// Compress/Decompress Chat (hub/cold_archive.rs): cold archive, listed by preview; opening
  /// decompresses. The reply's summary updates the list now.
  async coldArchive(sessionId: string, archived: boolean): Promise<void> {
    const session = await this.request("_acpmux/cold_archive", { sessionId, archived }, 60_000);
    if (session && typeof session === "object" && (session as SessionSummary).sessionId === sessionId)
      this.sessionChanged({ sessionId, session, kind: "cold_archive", recordKind: "cold_archive" } as SessionChanged);
  }
  /// Purge from acpmux history; the caller closes the tab after success.
  async purge(sessionId: string): Promise<void> {
    // Destructive: bind to the confirmed chat, never the mutable selection.
    if (!sessionId || sessionId !== this.selectedSessionId || sessionId !== this.actingSessionId)
      throw new Error(translate("error.notOpen"));
    this.purgingSessionId = sessionId;
    try {
      await this.request("_acpmux/kill", { sessionId, purge: true });
      if (this.selectedSessionId === sessionId) this.purgedSessionId = sessionId;
    } finally {
      if (this.purgingSessionId === sessionId) this.purgingSessionId = undefined;
    }
  }
  /// Move to Terminal (header/terminalMoveRow.ts): `_acpmux/kill`, no purge; terminal is sole
  /// writer. `ifIdle`: refuses `busy` while work is open.
  async releaseToTerminal(sessionId: string): Promise<void> {
    if (!sessionId || sessionId !== this.selectedSessionId) throw new Error(translate("error.notOpen"));
    await this.request("_acpmux/kill", { sessionId, purge: false, ifIdle: true });
  }
  /// Mark as Unread (cx-ncc.78): until next reshow.
  async markUnread(): Promise<void> {
    const sessionId = this.actingSessionId;
    if (!sessionId) throw new Error(translate("error.notOpen"));
    await this.typed("_acpmux/markUnread", { sessionId });
  }
  /// Tag fork `side` of `chat`: off the lists (cx-jlzsf).
  async markSide(sessionId: string, chat: string): Promise<void> {
    await this.request("_acpmux/side", { sessionId, chat });
  }
  /// Use tools (cx-thur3): toggle tool `id`; the reply's tools replace the chat's.
  async setTool(id: string, enabled: boolean): Promise<ToolApplied> {
    // Held switch: menu is prior chat's.
    const sessionId = this.actingSessionId;
    if (!sessionId) throw new Error(translate("error.notOpen"));
    const generation = this.selectionGeneration;
    const result = await this.request("_acpmux/set_tools", { sessionId, id, enabled });
    // Reply is stale after any switch, even back.
    if (
      generation === this.selectionGeneration &&
      this.selectedSessionId === sessionId &&
      this.summary &&
      Array.isArray(result?.tools)
    ) {
      this.summary = { ...this.summary, tools: result.tools, toolsMutable: result.toolsMutable };
      this.emit("session changed");
    }
    return toolApplied(result?.applied);
  }
  /// Sources folders: daemon persists and restarts the harness, same conversation.
  async setDirectories(
    additionalDirectories: readonly string[],
    renderedSessionId = this.actingSessionId,
    expectedAdditionalDirectories?: readonly string[],
  ): Promise<void> {
    const sessionId = renderedSessionId;
    if (!sessionId || sessionId !== this.actingSessionId) throw new Error(translate("error.notOpen"));
    const generation = this.selectionGeneration;
    const result = await this.request("_acpmux/set_directories", {
      sessionId,
      additionalDirectories: [...additionalDirectories],
      ...(expectedAdditionalDirectories ? { expectedAdditionalDirectories: [...expectedAdditionalDirectories] } : {}),
    });
    if (
      generation === this.selectionGeneration &&
      this.selectedSessionId === sessionId &&
      this.summary &&
      Array.isArray(result?.additionalDirectories)
    ) {
      this.summary = { ...this.summary, additionalDirectories: result.additionalDirectories };
      this.emit("session changed");
    }
  }
  /// Auto (autoSession/autoSession.ts, `_acpmux/auto_session/set`); `keepInCloud`: stay in Cloud
  /// when this Mac returns. Reply applies now.
  async setAutoSession(sessionId: string, auto: boolean, keepInCloud?: boolean): Promise<void> {
    if (!sessionId || sessionId !== this.selectedSessionId) throw new Error(translate("error.notOpen"));
    const generation = this.selectionGeneration;
    const result = await this.request(
      "_acpmux/auto_session/set",
      { sessionId, auto, ...(keepInCloud !== undefined ? { keepInCloud } : {}) },
      15_000,
    );
    this.takeAutoSession(sessionId, generation, autoSessionOf(result?.autoSession));
  }
  /// Mac's leftovers after a Cloud move (autoSession/leftover.ts, `_acpmux/auto_session/leftover`);
  /// Apply/Discard end the notice.
  async autoLeftover(sessionId: string, action: LeftoverAction): Promise<LeftoverShown | undefined> {
    if (!sessionId || sessionId !== this.selectedSessionId) throw new Error(translate("error.notOpen"));
    const generation = this.selectionGeneration;
    const result = await this.request("_acpmux/auto_session/leftover", { sessionId, action }, 60_000);
    if (action === "show") return leftoverShown(result);
    const kept = autoSessionOf(this.summary?.autoSession);
    const { leftover: _settled, ...rest } = kept ?? ({} as Partial<AutoSession>);
    this.takeAutoSession(
      sessionId,
      generation,
      autoSessionOf(result?.autoSession) ?? (kept ? (rest as AutoSession) : undefined),
    );
    return undefined;
  }
  /// Cloud events after `after` (`_acpmux/auto_session/transcript` v1), read-only. `undefined` when
  /// the chat runs here (`projection: null`) or a side predates it: show the local log.
  async autoTranscript(
    sessionId: string,
    after = 0,
  ): Promise<{ projection: Record<string, unknown>; events: unknown[]; more: boolean } | undefined> {
    if (!sessionId || sessionId !== this.selectedSessionId) throw new Error(translate("error.notOpen"));
    let result: any;
    try {
      result = await this.request("_acpmux/auto_session/transcript", { sessionId, after, version: 1 }, 15_000);
    } catch (error) {
      const { code, reason } = (error ?? {}) as { code?: unknown; reason?: unknown };
      if (code === METHOD_NOT_FOUND || code === "transport.method_refused" || reason === "auto.transcript_version")
        return undefined;
      throw error;
    }
    const projection = result?.projection;
    if (!projection || typeof projection !== "object") return undefined;
    return { projection, events: Array.isArray(result.events) ? result.events : [], more: result.more === true };
  }
  /// Unless the pane left the chat.
  private takeAutoSession(sessionId: string, generation: number, auto: AutoSession | undefined): void {
    if (!auto || generation !== this.selectionGeneration || this.selectedSessionId !== sessionId || !this.summary)
      return;
    this.summary = { ...this.summary, autoSession: auto };
    this.emit("session changed");
  }
  /// Offer (cx-807da) while drawn.
  offer(offerId: string): AcpmuxSessionOffer | undefined {
    const row = this.rows.get(this.offerRows.get(offerId) ?? "");
    return row?.offers?.find((offer) => offer.offerId === offerId);
  }
  /// A queued task result (busy, non-steering agent) draws as a received line.
  private queuedResult(msg: any, at: number): boolean {
    const received = offersShown() ? offerResult(msg) : undefined;
    if (!received) return false;
    const id = `received-${received.offerId}`;
    if (!this.receivedOffers.has(received.offerId) && !this.rows.has(id))
      this.rows.set(id, {
        id,
        version: 1,
        at,
        kind: OFFER_RESULT,
        text: String(msg.text ?? ""),
        received,
      });
    return true;
  }
  /// Composer queue with task results as received lines. Stable array per queue
  /// (conversation/queuedMessages.ts reads it).
  private shownQueue(): { id: string; prompt: string }[] {
    if (!offersShown()) return this.queue;
    if (this.shownQueueOf?.queue === this.queue) return this.shownQueueOf.shown;
    const shown = this.queue.filter((entry) => !entry.id.startsWith(OFFER_RESULT_PROMPT));
    const kept = shown.length === this.queue.length ? this.queue : shown;
    this.shownQueueOf = { queue: this.queue, shown: kept };
    return kept;
  }
  private shownQueueOf?: { queue: QueuedPrompt[]; shown: { id: string; prompt: string }[] };
  /// `promptSuggestions` toggled: redraw offers.
  suggestedTasksChanged(): void {
    if (!this.selectedSessionId || this.events.length === 0) return;
    this.rebuildKeepingLiveState();
    this.emit();
  }
  /// Do it here (cx-lo9yf); caller then sends the prompt as the person's.
  async offerHere(sessionId: string, offerId: string): Promise<void> {
    await this.request("_acpmux/offer_respond", { sessionId, offerId, outcome: "here" });
  }
  /// Dismiss; acpmux's record closes the chip.
  async dismissOffer(sessionId: string, offerId: string): Promise<void> {
    await this.request("_acpmux/offer_respond", { sessionId, offerId, outcome: "dismissed" });
  }
  /// Start on an offer's chip: starts the chat in `cwd` hidden, answers the offer (acpmux parents
  /// it to `sessionId`), then sends the prompt; a refused answer ends it. Returns the new chat.
  /// `picks` (offer/offerChoice.ts): agent and model follow the person's Options picks, else the
  /// offer's, else this chat's own agent and active model; a picked effort or mode goes under its
  /// own gesture ticket first, and a refusal ends the start.
  /// A repo tour's first task (repoTour/TourCard.tsx Start) starts the same with no offer; with
  /// `side`, acpmux tags it a side chat and `opened` shows it first. Trust restarts a trust question.
  async startTask(
    cwd: string,
    prompt: string,
    { harness, side, opened }: { harness?: string; side?: string; opened?: (sessionId: string) => unknown } = {},
  ): Promise<string> {
    const again = () => void this.startTask(cwd, prompt, { harness, side, opened }).catch(() => undefined);
    const child = (await this.newSession(newSessionParams({ cwd }, harness, false), again))?.sessionId;
    if (!child) throw new Error(translate("tour.startFailedUnknown"));
    const sessionId = String(child);
    if (side) {
      // Refused tag: plain listed chat; still runs.
      await this.markSide(sessionId, side).catch(() => undefined);
      await Promise.resolve(opened?.(sessionId)).catch(() => undefined);
    }
    void this.promptUnseen(sessionId, prompt);
    return sessionId;
  }
  async startOffer(
    sessionId: string,
    offer: AcpmuxSessionOffer,
    cwd: string,
    picks: OfferPicks = {},
    opened?: (sessionId: string) => unknown,
  ): Promise<string> {
    const suggesting = this.summary?.sessionId === sessionId ? this.summary : undefined;
    const target = resolveOfferStart(offer, picks, suggesting);
    const params = newSessionParams({ cwd }, target.harness, false, target.model);
    // Trust starts the offer again.
    const again = () => void this.startOffer(sessionId, offer, cwd, picks, opened).catch(() => undefined);
    const started = await this.newSession(params, again);
    const child = started?.sessionId;
    if (!child) throw new Error(translate("offer.failed"));
    // Skip held picks (harnessSwitch.ts `run`).
    const hasMode = picks.mode !== undefined && started?.modes?.currentModeId === picks.mode;
    const hasEffort =
      picks.effort !== undefined &&
      Array.isArray(started?.configOptions) &&
      started.configOptions.some(
        (option: { id?: unknown; currentValue?: unknown }) =>
          option.id === picks.effort?.configId && option.currentValue === picks.effort?.value,
      );
    try {
      await Promise.all([
        picks.mode &&
          !hasMode &&
          this.request("session/set_mode", {
            sessionId: String(child),
            modeId: picks.mode,
            ...gestureMeta(picks.modeTicket),
          }),
        picks.effort &&
          !hasEffort &&
          this.request("session/set_config_option", {
            sessionId: String(child),
            configId: picks.effort.configId,
            value: picks.effort.value,
            ...gestureMeta(picks.effortTicket),
          }),
      ]);
    } catch (error) {
      // Never run under unpicked settings.
      this.discard(String(child));
      throw error;
    }
    try {
      await this.request("_acpmux/offer_respond", {
        sessionId,
        offerId: offer.offerId,
        outcome: "accepted",
        childSessionId: String(child),
      });
    } catch (error) {
      this.discard(String(child));
      throw error;
    }
    await Promise.resolve(opened?.(String(child))).catch(() => undefined);
    void this.promptUnseen(String(child), offer.prompt);
    return String(child);
  }
  /// Prompt a hidden chat: attached hidden first, so the prompt's viewer attach marks nothing
  /// seen; it ends with the turn unless shown.
  private async promptUnseen(sessionId: string, text: string): Promise<void> {
    // A prompt acpmux refused shows in the chat itself.
    await this.promptSide(sessionId, text).catch(() => undefined);
  }
  /// `promptUnseen` that rejects as the prompt does, for `/side` (a `transport.` code: the host
  /// refused). Resolves at turn end. `attachments` go as a send's (#40066), oversized previews as
  /// links (promptBudget.ts), voice/frames only to capable agents. `gesture`: `bindSideGesture`'s,
  /// redeemed by prompt id.
  async promptSide(
    sessionId: string,
    text: string,
    attachments: ComposerAttachment[] = [],
    gesture?: { promptId: string; ticket: Promise<string | undefined> },
  ): Promise<void> {
    const capabilities = this.summary?.agentCapabilities?.promptCapabilities;
    const audible = takesAudio(capabilities, this.summary?.configOptions)
      ? attachments
      : attachments.filter((attachment) => attachment.kind !== "audio");
    const sendable = capabilities?.image === false ? withoutFrames(audible) : audible;
    const carried = sendable.length ? fitPromptBudget(text, sendable, {}, promptBudgetFor(this.socket)) : sendable;
    const ticket = gesture ? await gesture.ticket : undefined;
    await this.offerChildren.prompting(sessionId, () => {
      // Checked last, after ticket and attach.
      const hold = this.sendHold?.(sentWords(text, attachments));
      if (hold) throw Object.assign(new Error(hold), { code: COMPUTER_USE_HELD });
      return this.request("session/prompt", {
        sessionId,
        prompt: promptBlocks(text, carried),
        _meta: {
          acpmux: {
            promptId: gesture?.promptId ?? crypto.randomUUID(),
            // Tool mentions, as a send's (toolMentions.ts).
            ...(toolMentionsIn(text).length ? { context: toolMentionContext(toolMentionsIn(text)) } : {}),
          },
          ...(ticket ? { cmuxGesture: ticket } : {}),
        },
      });
    });
  }
  /// `/side` gesture bound to no chat yet, redeemed by prompt id (AgentPaneUserGestures
  /// `redeem`); not a send ticket.
  bindSideGesture(promptId: string = crypto.randomUUID()): { promptId: string; ticket: Promise<string | undefined> } {
    return { promptId, ticket: reservePromptGesture(promptId) };
  }
  /// In-place reply (conversation/IncomingMessageCard.tsx) as `cmux agent message --reply-to`:
  /// `_acpmux/app_reply` names both chats, the message and thread; acpmux verifies it
  /// (server/app_reply.rs), signs as this chat, and the app sends it (CmuxNextAgentPane
  /// AgentPaneAgentReply.swift). Stored under its own id with `Reply with`; `replyId` is the
  /// idempotency key, new per Send. Resolves once stored; rejects with the refusal.
  async reply(message: Pick<IncomingMessage, "sessionId" | "msgId" | "threadId">, text: string): Promise<void> {
    const from = this.selectedSessionId;
    // Strip `acp:` to acpmux's bare id.
    const to = message.sessionId?.replace(/^acp:/, "");
    const body = text.trim();
    if (!from || !to || to === from || !message.msgId || !body) throw new Error(translate("message.replyFailed"));
    await this.request("_acpmux/app_reply", {
      sessionId: from,
      to,
      replyTo: message.msgId,
      threadId: message.threadId ?? message.msgId,
      text: body,
      replyId: `m-${crypto.randomUUID()}`,
    });
  }
  /// Resolve a link or `HOST/NAME` (hub/locate.rs); only listed sessions, else rejects.
  async resolveSession(query: string): Promise<unknown> {
    const value = query.trim();
    if (!value) throw new Error(translate("error.notOpen"));
    return this.request("_acpmux/resolve", { query: value }, 10_000);
  }
  /// Inbox thread for an opened notice (conversation/InboxNoticeCard.tsx); marks nothing read.
  async inboxThread(threadId: string): Promise<InboxMessage[]> {
    const sessionId = this.selectedSessionId;
    if (!sessionId || !threadId) throw new Error(translate("error.notOpen"));
    const reply = (await this.request("_acpmux/inbox_thread", { sessionId, threadId }, 15_000)) as {
      messages?: unknown;
    } | null;
    return inboxMessages(Array.isArray(reply?.messages) ? reply.messages : []).reverse();
  }
  /// Inbox threads for the held surge panel (session-info/agentSide.ts); a snapshot reply
  /// replaces the row until a later event.
  async inboxThreads(): Promise<unknown> {
    const sessionId = this.selectedSessionId;
    if (!sessionId) throw new Error(translate("error.notOpen"));
    const reply = (await this.request("_acpmux/inbox_threads", { sessionId }, 15_000)) as {
      surge?: unknown;
    } | null;
    const counts = surgeCounts(reply?.surge);
    if (counts && this.selectedSessionId === sessionId) {
      this.surge = newerSurge(this.surge, { ...counts, seq: this.lastSeq });
      this.emit();
    }
    return reply;
  }
  /// One card per group, arrival order.
  private addOffer(offer: AcpmuxSessionOffer, at: number): void {
    const id = offer.groupId ? `offers-${offer.groupId}` : `offer-${offer.offerId}`;
    const row = this.rows.get(id);
    if (!row) {
      this.endAssistantSegment();
      this.streamingActivity = undefined;
    }
    const offers = [...(row?.offers ?? []).filter((item) => item.offerId !== offer.offerId), offer];
    this.offerRows.set(offer.offerId, id);
    this.rows.set(id, {
      id,
      version: (row?.version ?? 0) + 1,
      at: row?.at ?? at,
      kind: "sessionOffer",
      offers,
    });
  }
  /// Started, dismissed or done here.
  private answerOffer(msg: any): void {
    const offerId = String(msg.offerId ?? "");
    const id = this.offerRows.get(offerId);
    const row = id ? this.rows.get(id) : undefined;
    const outcome = ["accepted", "dismissed", "here"].includes(msg.outcome) ? msg.outcome : undefined;
    if (!id || !row?.offers || !outcome) return;
    const child = typeof msg.childSessionId === "string" ? { childSessionId: msg.childSessionId } : {};
    const offers = row.offers.map((offer) =>
      offer.offerId === offerId ? this.liveOffer({ ...offer, outcome, ...child }) : offer,
    );
    this.rows.set(id, { ...row, version: row.version + 1, offers });
    this.watchOfferChildren();
  }
  /// Adds chat status and last tool call.
  private liveOffer(offer: AcpmuxSessionOffer): AcpmuxSessionOffer {
    const { childStatus: _status, activity: _activity, ...rest } = offer;
    const child = rest.outcome === "accepted" ? rest.childSessionId : undefined;
    if (!child) return rest;
    const status = this.sessions.find((session) => session.sessionId === child)?.status;
    const activity = this.offerChildren.activity(child);
    return {
      ...rest,
      ...(typeof status === "string" ? { childStatus: status } : {}),
      ...(activity ? { activity } : {}),
    };
  }
  /// The chats started from the shown chat's offers.
  private offerChildIds(): string[] {
    return [...new Set(this.offerRows.values())].flatMap(
      (id) => this.rows.get(id)?.offers?.flatMap((offer) => (offer.childSessionId ? [offer.childSessionId] : [])) ?? [],
    );
  }
  /// Agent's child (started/startedSessions.ts).
  private isStartedChild(session: Session): boolean {
    return !!this.selectedSessionId && session.spawnedBy === this.selectedSessionId && startedCardsShown();
  }
  /// For subtitles (offer/offerChildren.ts).
  private watchOfferChildren(): void {
    this.offerChildren.want(
      this.offerChildIds().map((child) => ({
        child,
        status: this.sessions.find((session) => session.sessionId === child)?.status,
      })),
    );
  }
  private childChanged(child: string): void {
    for (const id of new Set(this.offerRows.values())) {
      const row = this.rows.get(id);
      if (!row?.offers?.some((offer) => offer.childSessionId === child)) continue;
      this.rows.set(id, {
        ...row,
        version: row.version + 1,
        offers: row.offers.map((offer) => this.liveOffer(offer)),
      });
    }
    this.watchOfferChildren();
    this.emitInFrame("offer child");
  }
  /// Health row (`_acpmux/harness/health`, cx-ny85); `rescan` finds harnesses first (post-install).
  async harnessHealth(id: string, options: { refresh?: boolean; rescan?: boolean } = {}): Promise<unknown> {
    const rows = await this.harnessHealthRows(options);
    return rows.find((row) => (row as { id?: unknown } | null)?.id === id);
  }
  private inFlightHarnessHealth?: Promise<unknown[]>;
  /// All health rows (last check unless `refresh`); picker shows signed-out (cx-ae9eb).
  async harnessHealthRows(options: { refresh?: boolean; rescan?: boolean } = {}): Promise<unknown[]> {
    const coalesce = !options.refresh && !options.rescan;
    if (coalesce && this.inFlightHarnessHealth) return this.inFlightHarnessHealth;
    const read = this.request("_acpmux/harness/health", {
      ...(options.refresh ? { refresh: true } : {}),
      ...(options.rescan ? { rescan: true } : {}),
    }).then((reply) => (Array.isArray(reply?.harnesses) ? reply.harnesses : []));
    if (!coalesce) return read;
    this.inFlightHarnessHealth = read;
    try {
      return await read;
    } finally {
      if (this.inFlightHarnessHealth === read) this.inFlightHarnessHealth = undefined;
    }
  }
  /// `_acpmux/forum/rules` (hq#2570).
  async forumRules(): Promise<unknown> {
    return this.request("_acpmux/forum/rules", {});
  }
  /// Daemon owns auth freshness (unknown without evidence); never cached health. Agent login
  /// (`agent_login` feature or `agent-login-v1`): a Cloud chat's sign-in card.
  get supportsAgentLogin(): boolean {
    return AGENT_LOGIN_CAPABILITIES.some((id) => this.capabilities?.has(id) || this.features.has(id));
  }
  /// Whether a new chat with no session yet signs its agent in on its machine (`agent_login_machine` in `initialize`'s features): the failed start's sign-in card (hq#11225).
  get supportsMachineLogin(): boolean {
    return this.features.has(AGENT_LOGIN_MACHINE_FEATURE);
  }
  /// Whether this acpmux serves the memory inbox (`memory-inbox-v1`).
  get supportsMemoryInbox(): boolean {
    return this.capabilities?.has(MEMORY_INBOX_CAPABILITY) === true || this.features.has(MEMORY_INBOX_CAPABILITY);
  }
  /// Starts `agent`'s own login on chat `sessionId`'s machine (`_acpmux/agent_login/start`; acpmux forwards a call naming a chat to its machine): the page to open, Codex's device code, and whether the page gives a code to paste back (Claude). With no `sessionId` (a new chat's, ``supportsMachineLogin``) it runs on the chat's machine itself.
  agentLoginStart(agent: string, sessionId: string | undefined): Promise<unknown> {
    return this.request("_acpmux/agent_login/start", { agent, ...(sessionId ? { sessionId } : {}) });
  }
  /// Finishes login `loginId` (`_acpmux/agent_login/finish`) with Claude's pasted `code`, or waits
  /// for Codex's approval; acpmux restarts chat `sessionId`'s agent signed in. No code in the wire log (wire.ts).
  agentLoginFinish(loginId: string, sessionId: string | undefined, code?: string): Promise<unknown> {
    return this.request("_acpmux/agent_login/finish", {
      loginId,
      ...(sessionId ? { sessionId } : {}),
      ...(code ? { code } : {}),
    });
  }
  /// Saves an API key for `agent` (`_acpmux/agent_login/api_key`) and restarts chat `sessionId`'s
  /// agent on it. No key in the wire log (wire.ts).
  agentLoginApiKey(agent: string, sessionId: string | undefined, key: string): Promise<unknown> {
    return this.request("_acpmux/agent_login/api_key", { agent, key, ...(sessionId ? { sessionId } : {}) });
  }
  /// Stops login `loginId` (`_acpmux/agent_login/cancel`).
  agentLoginCancel(loginId: string, sessionId: string | undefined): Promise<unknown> {
    return this.request("_acpmux/agent_login/cancel", { loginId, ...(sessionId ? { sessionId } : {}) });
  }
  /// Starts an account sign-in (`_acpmux/account/sign_in`): GitHub's on chat `sessionId`'s machine
  /// (only its owner may run it), or, with no chat named, a new Claude or ChatGPT account or
  /// Antigravity's Google sign-in on this Mac (`name`: a new Claude/ChatGPT account's typed name;
  /// the daemon lists it only once signed in). Returns the page and any one-time code, shown on
  /// its card only.
  accountSignInStart(
    family: "github" | "claude" | "codex" | "antigravity",
    sessionId?: string,
    name?: string,
  ): Promise<unknown> {
    return this.request("_acpmux/account/sign_in", {
      family,
      ...(sessionId ? { sessionId } : {}),
      ...(name ? { name } : {}),
    });
  }
  /// Waits for sign-in `loginId` (`_acpmux/account/sign_in.finish`); Claude's pasted `code` with it.
  /// No code in the wire log (wire.ts).
  accountSignInFinish(loginId: string, sessionId?: string, code?: string): Promise<unknown> {
    return this.request("_acpmux/account/sign_in.finish", {
      loginId,
      ...(sessionId ? { sessionId } : {}),
      ...(code ? { code } : {}),
    });
  }
  /// Stops sign-in `loginId` (`_acpmux/account/sign_in.cancel`).
  accountSignInCancel(loginId: string, sessionId?: string): Promise<unknown> {
    return this.request("_acpmux/account/sign_in.cancel", { loginId, ...(sessionId ? { sessionId } : {}) });
  }
  async sessionAuth(query: SessionAuthQuery, refresh = false): Promise<unknown> {
    if (!this.features.has("sessionAuth")) return UNKNOWN_AUTH;
    try {
      return await this.request("_acpmux/session/auth", {
        ...query,
        ...(refresh ? { refresh: true } : {}),
      });
    } catch (error) {
      // A host refusing the relay (AcpmuxPaneMethods allowlist) is no answer, like a daemon without
      // `sessionAuth`: unknown, never a sign-in prompt. `warnIfNotAllowlisted` logged it.
      if (error instanceof AcpmuxRpcError && refusedByHost(error)) return UNKNOWN_AUTH;
      throw error;
    }
  }
  /// Routes (`_acpmux/route/list`) with `sessionId`'s active one, for the composer's Account menu.
  /// Each says whether it `serves` the session's harness family; omitting `sessionId` reads global/family bindings.
  async routes(sessionId?: string): Promise<unknown> {
    return this.request("_acpmux/route/list", sessionId ? { sessionId } : {});
  }
  /// Chats' dot signatures (`session/signature`, cmux-wallpaper signature.rs): `{signatures: {<id>: Glyph}}`.
  /// Asked only while appearance.agentSignature is on (conversation/agentSignatureModel.ts), max 512 ids.
  async signatures(sessionIds: string[]): Promise<unknown> {
    return this.request("session/signature", { sessionIds: sessionIds.slice(0, 512) });
  }
  /// Binds chat `sessionId` to route `routeId` (null: default) via `_acpmux/chat/route.set`.
  /// acpmux restarts the harness and resumes the same agent session: now if idle, else after the turn.
  /// `stopWork` (a confirmed mid-session switch): the turn is cancelled and work below the chat ends.
  async setChatRoute(sessionId: string, routeId: string | null, stopWork = false): Promise<unknown> {
    const when = stopWork ? { when: "now", stopWork: true } : { when: "after-turn" };
    return this.request("_acpmux/chat/route.set", { sessionId, routeId, ...when });
  }
  /// Forks an active chat live onto another account route when its conversation lives in a
  /// separate account home (e.g. Antigravity or Claude isolated homes) and cannot resume in place.
  /// `stopTurn`: the chat left behind stops its turn, once the fork exists; a refused fork stops nothing.
  async forkToAccount(sessionId: string, routeId: string | null, stopTurn = false): Promise<string> {
    if (!this.canFork || !sessionId || this.actingSessionId !== sessionId) {
      // l10n-allow: composer's promise only; never shown.
      throw new Error("chat cannot fork");
    }
    return this.forkTo({ routeId, stopTurn });
  }
  /// Makes `routeId` the route every new chat of `family` starts on (`_acpmux/route/default.set`
  /// `family:<family>`, the binding Settings > Accounts shows as the family's default), or clears
  /// the family binding when `routeId` is null.
  async setFamilyRoute(family: string, routeId: string | null): Promise<unknown> {
    return this.request("_acpmux/route/default.set", { scope: `family:${family}`, routeId });
  }
  /// Edits a waiting prompt (`_acpmux/queue_edit`): `update` text, `move` to `index` (0 runs
  /// next), `send_now` or `interrupt`. `ok` is false when it no longer waits.
  /// When a non-steering harness's `steer` or `interrupt` will stop the running turn, enters the
  /// same optimistic stopping state as Stop immediately so the UI responds before the cancel RPC
  /// finishes (rolling back if acpmux refuses or the call fails).
  async editQueued(promptId: string, edit: QueueEdit): Promise<{ ok: boolean }> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return { ok: false };
    const optimisticStop =
      sessionId === this.selectedSessionId &&
      this.turnOpen &&
      !this.stopAffectsRunningTurn() &&
      this.stoppingAfterSeq === undefined &&
      (edit.op === "interrupt" || (edit.op === "steer" && this.summary?.steering === false));
    const stopSeq = optimisticStop ? this.lastSeq : undefined;
    if (optimisticStop) {
      const turnId = this.runningTurnId ?? this.summary?.turn?.turnId;
      this.interrupting = promptId;
      this.stoppingAfterSeq = stopSeq;
      this.stoppedTurnId = typeof turnId === "string" && turnId ? turnId : undefined;
      this.emit();
    }
    const rollbackStop = () => {
      if (!optimisticStop || this.selectedSessionId !== sessionId) return;
      let changed = false;
      if (this.stoppingAfterSeq === stopSeq && !this.stopAffectsRunningTurn()) {
        this.stoppingEnded();
        changed = true;
      }
      if (this.interrupting === promptId) {
        this.interrupting = undefined;
        changed = true;
      }
      if (changed) this.emit();
    };
    try {
      const result = await this.request("_acpmux/queue_edit", {
        sessionId,
        promptId,
        ...edit,
      });
      if ((result as { ok?: boolean } | null)?.ok !== true) rollbackStop();
      return result as { ok: boolean };
    } catch (error) {
      rollbackStop();
      throw error;
    }
  }
  /// Answers a permission: `optionId` picks an option (absent cancels), `answers` carries a
  /// question's harness-shaped answers (question/model.ts `reply`). An option pick or answer first
  /// takes a gesture ticket for this exact prompt, option, answers and annotations
  /// (`transport.gesture`); the host signs a cross-machine allow only for that pick (cx-0q7o).
  async permission(
    permissionId: string,
    optionId?: string,
    answers?: Record<string, unknown>,
    /// Another chat's ask (Needs you list); default the shown chat.
    session?: string,
    /// Claude Code's AskUserQuestion annotations (question/model.ts `reply`).
    annotations?: Record<string, unknown>,
  ): Promise<void> {
    const sessionId = session ?? this.actingSessionId;
    // Nothing was sent: refuse, so a waiting card lets the person answer again.
    // l10n-allow: never shown.
    if (!sessionId) throw new Error("no chat to answer in");
    const ticket =
      optionId === undefined
        ? undefined
        : await postNative<{ ticket?: string }>("transport.gesture", {
            intent: {
              method: "_acpmux/permission_respond",
              params: {
                sessionId,
                permissionId,
                optionId,
                ...(answers === undefined ? {} : { answers }),
                ...(annotations === undefined ? {} : { annotations }),
              },
            },
          }).then(
            (reply) => reply?.ticket,
            () => undefined,
          );
    await this.typed("_acpmux/permission_respond", {
      sessionId,
      permissionId,
      ...(optionId === undefined ? {} : { optionId }),
      ...(answers === undefined ? {} : { answers }),
      ...(annotations === undefined ? {} : { annotations }),
      ...gestureMeta(ticket),
    });
  }
  /// Builds a plan (`_acpmux/plan/build`): `here` approves it in this chat; `worktree` and
  /// `compare` start new-worktree sub-sessions (one, or one per harness) and answer the ask. Takes a
  /// gesture ticket for that exact build. `plan` is the person's edit, used instead.
  async planBuild(
    permissionId: string,
    target: PlanBuildTarget,
    session?: string,
    plan?: string,
  ): Promise<PlanBuildReply> {
    const sessionId = session ?? this.actingSessionId;
    // l10n-allow: never shown.
    if (!sessionId) throw new Error("no chat to build in");
    const params = { sessionId, permissionId, target, ...(plan === undefined ? {} : { plan }) };
    const ticket = await postNative<{ ticket?: string }>("transport.gesture", {
      intent: { method: "_acpmux/plan/build", params },
    }).then(
      (reply) => reply?.ticket,
      () => undefined,
    );
    return (await this.request("_acpmux/plan/build", { ...params, ...gestureMeta(ticket) })) as PlanBuildReply;
  }
  /// A plan build's runs side by side (`_acpmux/plan/compare`): state and diff each.
  async planCompare(buildId: string, session?: string): Promise<PlanCompareReply> {
    const sessionId = session ?? this.actingSessionId;
    // l10n-allow: shown as the compare card's error.
    if (!sessionId) throw new Error("no chat to compare in");
    return (await this.request("_acpmux/plan/compare", { sessionId, buildId })) as PlanCompareReply;
  }
  /// Keeps one run of a plan build (`_acpmux/plan/keep`); the others are archived.
  async planKeep(buildId: string, keep: string, session?: string): Promise<PlanCompareReply> {
    const sessionId = session ?? this.actingSessionId;
    // l10n-allow: shown as the compare card's error.
    if (!sessionId) throw new Error("no chat to keep a build in");
    return (await this.request("_acpmux/plan/keep", { sessionId, buildId, keep })) as PlanCompareReply;
  }
  /// Answers a secret card: `value` provides it (acpmux keeps it in memory, gives the agent a
  /// one-use ref), none declines. `keepAs` also stores it as that key (`Hub::keep_card_value`).
  /// Never in the wire log (wire.ts).
  async secret(secretId: string, value?: string, keepAs?: string): Promise<void> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return;
    try {
      await this.request("_acpmux/secret_submit", {
        sessionId,
        secretId,
        ...(value ? { value } : {}),
        ...(value && keepAs ? { keepAs } : {}),
      });
    } catch (error) {
      // A card acpmux no longer has: close it. Other refusals keep it.
      const message = error instanceof Error ? error.message : "";
      if (!SECRET_GONE.some((gone) => message.includes(gone))) throw error;
      if (this.pendingSecret?.secretId === secretId) this.pendingSecret = undefined;
      this.emit();
    }
  }
  async permissionGroup(groupId: string, revision: number, decision: PermissionDecision): Promise<void> {
    // During a switch hold the drawn card is the previous chat's while the client reads the next:
    // refuse, so the next chat's permission state gets no error.
    if (this.snapshotHold && this.shownSessionId !== this.selectedSessionId)
      throw new Error(translate("permission.error.selectionChanged"));
    await this.permissions.respond(groupId, revision, decision);
  }
  /// Unanswered detaches by chat. A chat left repeatedly (A, B, A, B) chains its detaches: the
  /// entry settles only when all sent so far answered, so an attach waiting on it never beats one.
  /// Entries live until then (reply, refusal or socket close), so the map stays small.
  private detaching = new Map<string, Promise<void>>();
  private detachInBackground(sessionId: string): void {
    const earlier = this.detaching.get(sessionId);
    const reply = this.typed("_acpmux/detach", { sessionId }).then(
      () => undefined,
      () => undefined,
    );
    const sent: Promise<void> = Promise.all([earlier, reply]).then(() => {
      if (this.detaching.get(sessionId) === sent) this.detaching.delete(sessionId);
    });
    this.detaching.set(sessionId, sent);
  }
  /// `adopting`: the spare page's open of its tab's chat (`adoptSession`); a chat the list lacks
  /// that fails to attach keeps its drawn tail for `adoptSession` to explain or drop.
  /// Shows and attaches `sessionId`: the chat once attached, undefined when another chat's
  /// selection won. A newer select of this same chat (store sub fell, `chatRows.fell`; re-pick)
  /// decides for this one: never undefined while that open attached it (issue 44964: a New Tab's
  /// first send read the superseded open as "cmux did not start a session").
  select(sessionId: string, adopting = false, keepHold?: { key?: number }): Promise<string | undefined> {
    const opening = this.selectOnce(sessionId, adopting, keepHold);
    const mine: { sessionId: string; result: Promise<string | undefined> } = { sessionId, result: opening };
    const sameChatAfter = () => {
      const newer = this.latestSelect;
      return newer !== mine && newer?.sessionId === sessionId ? newer.result : undefined;
    };
    mine.result = opening.then(
      (selected) => selected ?? sameChatAfter(),
      (error: unknown) => {
        const after = sameChatAfter();
        if (after) return after;
        throw error;
      },
    );
    this.latestSelect = mine;
    return mine.result;
  }
  /// The newest `select`, read by an older one of the same chat whose generation moved.
  private latestSelect?: { sessionId: string; result: Promise<string | undefined> };

  private async selectOnce(
    sessionId: string,
    adopting: boolean,
    keepHold?: { key?: number },
  ): Promise<string | undefined> {
    this.pendingPeerTrust = undefined;
    this.refusedPeerTrust = undefined;
    const previousSessionId = this.selectedSessionId;
    // Switch trace: selection to kept-tail paint and to attached-chat paint.
    const switchTrace =
      previousSessionId !== sessionId ? actionTrace.beginSwitch(sessionId, previousSessionId) : undefined;
    // Chat already on screen (re-picked, or relisted after leaving): with no tail of its own, that
    // frame stays until the attach is in, keeping its rows (`shownRowsToKeep`); the host or Mac
    // copy may hold fewer rows and would flicker.
    const onScreen = this.drawn?.sessionId === sessionId && this.drawn.rows.length > 0;
    // Refresh the full loaded transcript, not the 400-record cache. Capture before changing the
    // generation or resetting events so older replies survive a slow attach.
    const fullRefreshTail = onScreen && previousSessionId === sessionId ? this.currentTail(true) : undefined;
    // The chat being left is kept for its next open while still selected. The host's copy goes
    // after the switch paints (tailCache.ts `writeHostTailSoon`).
    this.rememberCurrentTail(true, true, previousSessionId !== sessionId);
    // Tail of a chat that left the list while drawn (`selectFallbackSession`), taken once.
    const leftTail = this.leftTail?.sessionId === sessionId ? this.leftTail.tail : undefined;
    this.leftTail = undefined;
    const generation = ++this.selectionGeneration;
    if (adopting) this.adoptingSelectionGeneration = generation;
    // Perf watch's chat-switch span (perfReporter.ts); one boolean check when off.
    if (previousSessionId !== undefined && previousSessionId !== sessionId)
      acpmuxPerf.markChatSwitch(sessionId, () => this.perfTransport(sessionId));
    if (this.purgedSessionId !== sessionId) this.purgedSessionId = undefined;
    // What the pane shows stays drawn until this chat's attach page is in.
    let hold = this.holdSnapshots(SWITCH_HOLD_MS);
    this.selectedSessionId = sessionId;
    if (previousSessionId !== sessionId) {
      this.cursor = undefined;
      this.onScreen = undefined;
      this.sentSeen = undefined;
    }
    this.missingSession = undefined;
    this.openRefusal = undefined;
    this.missingReason = undefined;
    this.missingAmbiguous = false;
    // A hidden pane or an away reader does not see the opened chat: it stays unread until the page
    // shows (`showChanged`) or they return (`attentionChanged`), e.g. `reopenMissing`. A hand pick
    // here means the reader is present.
    if (readerHere()) this.markSeen(sessionId);
    if (this.earlyAttach) this.dropEarly(this.earlyAttach, true);
    this.resetSessionState("select");
    // A chat this page read draws from its last visit on the switch frame; the attach then lays
    // current state over it (Leo: "instant if cached"). Relisted while held prefers its full loaded
    // tail. A chat left on the store draws its kept window instead of its v1 tail.
    const keptWindow = this.chatRows.drawKept(sessionId, this.capabilities);
    if (keptWindow) {
      this.seedListedSummary();
      this.keptStoreTurn = this.chatRows.view(sessionId)?.tailTurnId;
    }
    const tailToDraw = fullRefreshTail ?? (onScreen ? leftTail : undefined);
    let keptThrough = keptWindow ? 0 : this.drawKeptTail(sessionId, tailToDraw);
    let detachedPrevious = false;
    let early: EarlyAttach | undefined;
    const earlyToken = this.copyAttaches;
    if (keptThrough === 0 && !onScreen && !keptWindow) {
      // Overlap leaving the previous chat and requesting `_acpmux/attach` with the host tail IPC
      // so a tail-cache miss never stalls the daemon round trip.
      if (previousSessionId && previousSessionId !== sessionId) {
        this.detachInBackground(previousSessionId);
        detachedPrevious = true;
      }
      if (
        previousSessionId !== sessionId &&
        !this.detaching.has(sessionId) &&
        !this.chatRows.asks(this.capabilities) &&
        this.socket?.readyState === WebSocket.OPEN
      ) {
        const askedRow = this.sessions.find((session) => session.sessionId === sessionId);
        if (typeof askedRow?.peer !== "string") {
          const watch: AttachWatch = { sessionId, seen: new Map() };
          this.attachWatch = watch;
          early = {
            sessionId,
            generation,
            watch,
            switchAsked: false,
            sent: this.sendAttach(sessionId, generation, true),
            live: [],
          };
          early.sent.attaching.catch(() => undefined);
          this.earlyAttach = early;
        }
      }
      // A chat only another tab read: the host's tail draws it here, one in-process round trip versus
      // a daemon one. A read-ahead already out (hover before press) is waited on briefly.
      const ahead = this.readingAhead.get(sessionId);
      await Promise.all([
        readHostTail(sessionId).catch(() => undefined),
        ahead
          ? Promise.race([ahead, new Promise<void>((resolve) => setTimeout(resolve, READ_AHEAD_WAIT_MS))])
          : undefined,
      ]);
      if (generation === this.selectionGeneration && this.selectedSessionId === sessionId)
        keptThrough = this.drawKeptTail(sessionId);
      // A peer chat no tab read: the Mac's copy, so a paused or offline machine still opens on its
      // history (peerCopy.ts).
      if (keptThrough === 0) keptThrough = await this.drawPeerCopy(sessionId, generation);
      if (generation === this.selectionGeneration) this.seedListedSummary();
      if (
        early &&
        this.earlyAttach === early &&
        (generation !== this.selectionGeneration ||
          this.selectedSessionId !== sessionId ||
          earlyToken !== this.copyAttaches)
      ) {
        this.dropEarly(early, true);
        early = undefined;
      }
      if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) {
        this.releaseSnapshots(hold);
        return undefined;
      }
    }
    if (keptThrough > 0 || keptWindow) {
      this.drewKeptTail = true;
      this.emit("selected");
      this.releaseSnapshots(hold);
      actionTrace.switchTailShown(switchTrace);
    }
    const mine = this.copyAttaches;
    // After the kept draw is on screen the switch is asked, and the v1 attach goes after its answer.
    // With the switch off nothing waits.
    const onStore = this.chatRows.asks(this.capabilities) && (await this.chatRows.choose(sessionId, this.capabilities));
    if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) {
      if (early && this.earlyAttach === early) this.dropEarly(early, true);
      this.releaseSnapshots(hold);
      return undefined;
    }
    if (!onStore) {
      this.chatRows.close();
      // A kept window whose chat fell to v1 stays until the v1 attach's page replaces it.
      if (keptWindow) hold = this.holdSnapshots(SWITCH_HOLD_MS);
    } else if (onStore && !this.chatRows.view(sessionId)) {
      // Its first window ends the hold, not the attach (`chatRows`, `rows`).
      this.storeHold = hold;
      hold = 0;
    }
    let attachedOk = false;
    try {
      // The chat being left is detached alongside the attach: acpmux keeps one subscription per chat
      // (server/view.rs), so another chat's detach never touches it, and awaiting cost every switch a
      // round trip. Only a detach of this same chat (away and back) is awaited, since acpmux runs each
      // request on its own task and a late detach would drop the new subscription. A refused detach
      // never stops the open.
      if (!detachedPrevious && previousSessionId && previousSessionId !== sessionId)
        this.detachInBackground(previousSessionId);
      const detaching = this.detaching.get(sessionId);
      if (detaching) await detaching;
      else if (previousSessionId === sessionId)
        await this.typed("_acpmux/detach", { sessionId }).catch(() => undefined);
      if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return undefined;
      if (mine !== this.copyAttaches) return sessionId;
      if (early && earlyToken !== this.copyAttaches) {
        this.dropEarly(early, true);
        early = undefined;
      }
      await this.attach(sessionId, generation, keptThrough, 1, early);
      early = undefined;
      // A reconnect's attach took over: its outcome decides.
      if (mine !== this.copyAttaches) return sessionId;
      attachedOk = true;
    } catch (error) {
      // A reconnect's attach took over: its outcome decides.
      if (mine !== this.copyAttaches) return sessionId;
      // A peer chat whose machine is down keeps its draw, marked as the Mac's copy.
      if (await this.keepPeerCopy(sessionId, generation, error)) return sessionId;
      // Unreadable chat: a tail from this page's memory must not stay as if it were the chat, so the
      // pane drops it and says so. An adopted chat the list lacks (machine still connecting) keeps
      // it: `adoptSession` draws it under the reason, with no empty frame between.
      const listed = this.sessions.some((session) => session.sessionId === sessionId);
      if (generation === this.selectionGeneration && this.selectedSessionId === sessionId) {
        if (keptThrough > 0) {
          if (!adopting || listed) this.dropDrawnTail(sessionId, listed);
        } else if (!adopting) {
          this.emit(this.socket?.readyState === WebSocket.OPEN ? "failed" : "disconnected");
        }
      }
      throw error;
    } finally {
      if (early && this.earlyAttach === early) this.dropEarly(early, true);
      const kept =
        attachedOk &&
        keepHold !== undefined &&
        hold > 0 &&
        generation === this.selectionGeneration &&
        this.selectedSessionId === sessionId &&
        this.summary?.sessionId === sessionId;
      if (kept) keepHold.key = hold;
      else this.releaseSnapshots(hold);
    }
    const selected =
      generation === this.selectionGeneration && this.selectedSessionId === sessionId ? sessionId : undefined;
    if (selected && this.summary?.sessionId !== selected) {
      // A daemon answering an attach with events but no session detail is a failed selection: leave
      // the client unselected, so a recovered New Tab cannot send into the malformed target via
      // ensureSession's fast path.
      this.leave();
      // l10n-allow: host protocol error; never shown.
      throw new Error("chat attach did not return a matching session summary");
    }
    if (selected) actionTrace.switchAttached(switchTrace);
    return selected;
  }

  /// While a chat opens (connect, switch, new chat's first send, fallback), no snapshot draws until
  /// its attach page is in: the pane keeps what it showed, then draws the chat whole, never the
  /// emptied state between (New chat screen, blank transcript, no composer, access chip or
  /// permission state; Leo 2026-10-19, test/agent-pane-switch-frames.test.ts). A slow open draws
  /// after its limit. One hold at a time; a newer replaces it.
  private snapshotHold?: {
    key: number;
    timer: ReturnType<typeof setTimeout>;
    connection?: string;
    released: Promise<void>;
    release: () => void;
    /// Ends with the next snapshot, which it draws (`releaseSnapshotsOnEmit`).
    untilEmit?: boolean;
  };
  private holdKeys = 0;
  /// The chat the last snapshot drawn showed.
  private shownSessionId?: string;

  /// The chat a person's action (Stop, answer, pick, archive) is for: the one on screen. During a
  /// hold the pane draws the previous chat while `selectedSessionId` names the next; actions from
  /// the drawn chat must not reach the hidden one.
  private get actingSessionId(): string | undefined {
    return this.snapshotHold && this.shownSessionId !== undefined ? this.shownSessionId : this.selectedSessionId;
  }

  private holdSnapshots(limitMs: number): number {
    const key = ++this.holdKeys;
    const before = this.snapshotHold;
    if (before) clearTimeout(before.timer);
    let release = () => {};
    const released = new Promise<void>((resolve) => (release = resolve));
    // Whoever waited on the hold before waits on this one.
    if (before) void released.then(before.release);
    this.snapshotHold = {
      key,
      connection: before?.connection,
      released,
      release,
      timer: setTimeout(() => this.releaseSnapshots(key), limitMs),
    };
    return key;
  }

  /// Hold `key` ends with the next snapshot, drawing it: the state a failure's handling commits,
  /// not what was held back. Its limit still ends it if nothing is drawn.
  private releaseSnapshotsOnEmit(key: number): void {
    if (this.snapshotHold?.key !== key) return;
    this.snapshotHold.untilEmit = true;
  }

  /// Ends hold `key` and draws the held snapshot, if any.
  private releaseSnapshots(key: number): void {
    if (this.snapshotHold?.key !== key) return;
    clearTimeout(this.snapshotHold.timer);
    const { connection, release } = this.snapshotHold;
    this.snapshotHold = undefined;
    // A closed client draws nothing (its pane has a new client).
    if (connection !== undefined && !this.closed) this.emit(connection);
    release();
  }
  /// The one route of a trust refusal (cx-nn3e): acpmux refuses `session/new`, `session/prompt` and
  /// prewarm in a folder without Trust (`trust_gate.rs`). Callers hand the refusal here with the
  /// step to re-run after Trust; the pane shows one question. A refusal before the pane set its
  /// route waits for it.
  get onTrustRefused(): TrustRoute | undefined {
    return this.trustRoute;
  }
  set onTrustRefused(route: TrustRoute | undefined) {
    this.trustRoute = route;
    const waiting = this.waitingTrust;
    this.waitingTrust = undefined;
    if (route && waiting && !this.closed && waiting.generation === this.selectionGeneration)
      route(waiting.refusal, waiting.again, waiting.declined);
  }
  /// Only a successful retry of this pending peer start retires its trust question.
  onPeerSessionStarted?: () => void;
  private trustRoute?: TrustRoute;
  private trustCancellation = 0;
  /// Cancels the retry intent without navigating. Refusals keep their request-time generation, so
  /// replacing the UI callback cannot revive a canceled request.
  cancelTrustRefusals(): void {
    this.trustCancellation += 1;
    this.waitingTrust = undefined;
  }
  private waitingTrust?: { refusal: TrustRefusal; again?: () => void; declined?: () => void; generation: number };

  /// True when `error` is a trust refusal, which went to the route.
  routeTrustRefusal(error: unknown, again?: () => void, declined?: () => void): boolean {
    const refusal = trustRefusal(error);
    if (!refusal) return false;
    if (this.closed) return true;
    if (this.trustRoute) this.trustRoute(refusal, again, declined);
    else this.waitingTrust = { refusal, again, declined, generation: this.selectionGeneration };
    return true;
  }
  /// `session/new` for every caller: a trust refusal goes to the route, then rejects.
  private async newSession(
    params: Record<string, unknown>,
    again?: () => void,
    current: () => boolean = () => true,
    failed?: (error: unknown) => void,
    declined?: () => void,
    fenced = true,
  ): Promise<any> {
    const generation = this.selectionGeneration;
    const trustCancellation = this.trustCancellation;
    // The new chat's trace: the request carries its id, so acpmux's start lands beside it.
    const trace = actionTrace.begin("new_chat");
    const meta = (params._meta as Record<string, unknown> | undefined) ?? {};
    const traced = trace ? { ...params, _meta: { ...meta, traceparent: traceparentOf(trace.traceId) } } : params;
    try {
      const result = await this.request("session/new", traced);
      actionTrace.step(trace, "request_to_session", LOCAL_ROUND_TRIP_FLOOR_US);
      actionTrace.stepAtPaint(trace, "request_to_paint", FRAME_FLOOR_US);
      // A canceled start owns neither the next Trust question nor one-shot startup defaults. A start
      // whose caller owns cancellation (`fenced` false: a harness switch, which selecting the same chat
      // moves on, issue 44964) is fenced on Trust only. A dropped session is discarded.
      if ((fenced && generation !== this.selectionGeneration) || trustCancellation !== this.trustCancellation) {
        // Only a start this request made fresh is ours to end. An adopt resumes the person's own
        // conversation, which acpmux may have bound to another pane: never killed here.
        const adopting = Boolean((params._meta as { acpmux?: { adopt?: unknown } } | undefined)?.acpmux?.adopt);
        if (result?.sessionId && !this.closed && !adopting) this.discard(String(result.sessionId));
        return undefined;
      }
      return result;
    } catch (error) {
      const ownsRefusal =
        generation === this.selectionGeneration && current() && trustCancellation === this.trustCancellation;
      failed?.(error);
      if (ownsRefusal) this.routeTrustRefusal(error, again, declined);
      throw error;
    }
  }
  /// Reserve the chip's gesture before preparing the checkout. Trust can hold preparation;
  /// only the final launch spends the exact-parameter ticket, once.
  async fixFromLink(url: string, cwd?: string, harness?: string, model?: string): Promise<string | undefined> {
    this.cancelTrustStart?.();
    const generation = this.selectionGeneration;
    const trustCancellation = this.trustCancellation;
    const params = { url, ...(cwd ? { cwd } : {}), ...(harness ? { harness } : {}), ...(model ? { model } : {}) };
    const ticket = postNative<{ ticket?: string }>("transport.gesture", {
      intent: { method: "chat.fix_from_link", params },
    }).then(
      (reply) => reply?.ticket,
      () => undefined,
    );
    return new Promise<string>((resolve, reject) => {
      let settled = false;
      let running = false;
      const finish = (id?: string, error?: unknown) => {
        if (settled) return;
        settled = true;
        if (this.cancelTrustStart === cancel) this.cancelTrustStart = undefined;
        if (id) resolve(id);
        else reject(error ?? startCancelled());
      };
      const cancel = () => {
        if (settled) return;
        this.cancelTrustRefusals();
        finish();
      };
      const current = () =>
        !this.closed && generation === this.selectionGeneration && trustCancellation === this.trustCancellation;
      const launch = async () => {
        const proof = await ticket;
        if (!current() || settled) return cancel();
        const result = await this.request("chat.fix_from_link", { ...params, ...gestureMeta(proof) }, 120_000);
        if (!current()) return cancel();
        const sessionId = typeof result?.sessionId === "string" ? result.sessionId : undefined;
        // l10n-allow: internal transport failure; the user sees the host error surface.
        finish(sessionId, sessionId ? undefined : new Error("fix-from-link did not return a session"));
      };
      const run = () => {
        if (settled || running) return;
        if (!current()) return cancel();
        running = true;
        void this.request("chat.fix_from_link.prepare", params, 120_000).then(
          () => void launch().catch((error: unknown) => finish(undefined, error)),
          (error: unknown) => {
            running = false;
            if (settled) return;
            if (!current()) return cancel();
            // The daemon checks its canonical checkout root, auto-discovered or reached via a subfolder.
            // Retrying preparation never launches an agent.
            if (!this.routeTrustRefusal(error, run, cancel)) finish(undefined, error);
          },
        );
      };
      this.cancelTrustStart = cancel;
      run();
    });
  }

  /// A new session in `cwd`, else the inherited cwd, else acpmux's default.
  /// `noProject`: start in the host's agent-home folder, never the inherited cwd.
  /// `model`: model to start on (a chat on another machine uses the one the page showed).
  /// `waitForTrust`: New Tab owns the first prompt; stay pending through its Trust answer only if
  /// this connection can record one, else reject so the retained draft can retry.
  /// `forSend`: a send starts this chat (ensureSession), so its hand-off turn is asked ahead (`handoffAhead`).
  create(
    harness: string | undefined = this.host.harness,
    cwd?: string,
    peer?: string,
    noProject = false,
    model: string | undefined = this.host.model,
    waitForTrust = false,
    forSend = false,
    cloudRegistryId?: string,
    keepHold?: { key?: number },
  ): Promise<string | undefined> {
    this.cancelTrustStart?.();
    const generation = this.selectionGeneration;
    // One-shot startup picks a successful start consumes (startSession): a start the person left
    // gives them back, so the pane's next new chat still uses them (issue 44964).
    const picks = { cwd: this.host.cwd, harness: this.host.harness, model: this.host.model, peer: this.host.peer };
    const folders = this.newChatFolders;
    const started = (async () => {
      // The New Tab request still owns its draft, attachments and machine. Trust resumes this same
      // promise, so its sender runs once and never targets an unmounted composer.
      const canAnswerTrust = this.origin !== "remote" || this.extensions.includes("acp.trust.set");
      const sessionId =
        waitForTrust && canAnswerTrust
          ? await new Promise<string | undefined>((resolve, reject) => {
              let settled = false;
              let running = false;
              const finish = (id?: string, error?: unknown) => {
                if (settled) return;
                settled = true;
                if (this.cancelTrustStart === cancel) this.cancelTrustStart = undefined;
                if (error) reject(error);
                else resolve(id);
              };
              const cancel = () => {
                if (settled) return;
                // The request can still reply after this settles. Fence its refusal before a newer start
                // installs a retry it would overwrite.
                this.cancelTrustRefusals();
                finish();
              };
              this.cancelTrustStart = cancel;
              const run = () => {
                if (this.closed || generation !== this.selectionGeneration) return cancel();
                if (settled || running) return;
                running = true;
                void this.startSession(
                  harness,
                  cwd,
                  peer,
                  run,
                  noProject,
                  model,
                  () => finish(undefined, startCancelled()),
                  false,
                  cloudRegistryId,
                ).then(
                  (id) => finish(id),
                  (error: unknown) => {
                    running = false;
                    if (!isTrustRefusal(error)) finish(undefined, error);
                  },
                );
              };
              run();
            })
          : await this.startSession(
              harness,
              cwd,
              peer,
              () =>
                void this.create(harness, cwd, peer, noProject, model, false, false, cloudRegistryId).catch(
                  () => undefined,
                ),
              noProject,
              model,
              undefined,
              false,
              cloudRegistryId,
            );
      // A user who opened another chat while session/new was out owns the selection.
      if (this.closed || generation !== this.selectionGeneration) {
        if (sessionId && !this.closed) {
          this.discard(sessionId);
          this.host = {
            ...this.host,
            cwd: this.host.cwd ?? picks.cwd,
            harness: this.host.harness ?? picks.harness,
            model: this.host.model ?? picks.model,
            peer: this.host.peer ?? picks.peer,
          };
          this.newChatFolders ??= folders;
        }
        return undefined;
      }
      if (sessionId) this.startedChat = { sessionId, visit: generation };
      if (!sessionId) return undefined;
      return await this.select(sessionId, false, keepHold);
    })();
    const tracked = started.finally(() => {
      if (this.creating === tracked) this.creating = undefined;
    });
    // A rejection is the caller's to handle; the tracked copy only orders sends behind it.
    tracked.catch(() => undefined);
    this.creating = tracked;
    return started;
  }
  /// Folders the next new chat sees beside its own (Add folder…, extraFolders.ts) and their machine:
  /// sent as `additionalDirectories` in `session/new` only when it starts on that machine, then dropped.
  private newChatFolders?: ExtraFolderDraft;
  setNewChatFolders(draft: ExtraFolderDraft | undefined): void {
    this.newChatFolders = draft?.folders.length ? draft : undefined;
  }
  /// `session/new` without showing it: a harness switch starts the session behind the pane's chat
  /// and shows it once ready (harnessSwitch.ts). `again` re-runs the caller's step after a Trust answer.
  async startSession(
    harness?: string,
    cwd?: string,
    peer?: string,
    again?: () => void,
    noProject = false,
    model?: string,
    declined?: () => void,
    restricted = false,
    cloudRegistryId?: string,
  ): Promise<string | undefined> {
    const startHost = newSessionHost(this.host, cwd, peer, noProject);
    const folders = this.newChatFolders;
    const onMachine = folders && folders.machine === (startHost.peer || "local") ? folders.folders : undefined;
    const pending = { peer: startHost.peer, generation: this.selectionGeneration };
    // Auto's start (holdAutoPlace): never on a named machine or an adopt.
    const autoPlace = this.autoPlaceStart === pending.generation && !startHost.peer && !startHost.adopt;
    this.pendingPeerTrust = pending;
    this.refusedPeerTrust = undefined;
    this.waitingTrust = undefined;
    if (autoPlace) this.admissionWait = pending;
    this.emit();
    const result = await this.newSession(
      newSessionParams(
        startHost,
        harness,
        noProject,
        model,
        extraFoldersParam(onMachine, startHost.cwd),
        restricted,
        cloudRegistryId,
        autoPlace,
      ),
      again,
      () => this.pendingPeerTrust === pending && (!pending.peer || !this.selectedSessionId),
      (error) => {
        if (this.pendingPeerTrust !== pending) return;
        this.pendingPeerTrust = undefined;
        if (!this.selectedSessionId && !this.closed && trustRefusal(error))
          this.refusedPeerTrust = { peer: pending.peer, generation: pending.generation };
        this.emit();
      },
      declined,
      // A local start's caller fences it (`create`, HarnessSwitch); a peer start is fenced below.
      Boolean(pending.peer),
    ).catch((error) => {
      this.admissionWaitEnded(pending, true);
      throw error;
    });
    this.admissionWaitEnded(pending, false);
    const admission = result?._meta?.acpmux?.admission;
    const wasShown = this.startupAdmission !== undefined;
    this.startupAdmission =
      typeof result?.sessionId === "string" && admission?.scalingUp === true
        ? { sessionId: result.sessionId, scalingUp: true }
        : undefined;
    if (this.startupAdmission || wasShown) this.emit();
    // A deferred local harness switch leaves the displayed chat at first Send; HarnessSwitch owns
    // its cancellation. Only peer starts use this fence.
    if (
      this.closed ||
      (pending.peer && (this.pendingPeerTrust !== pending || pending.generation !== this.selectionGeneration))
    ) {
      if (result?.sessionId && !this.closed) this.discard(String(result.sessionId));
      return undefined;
    }
    if (
      result?.sessionId &&
      pending.peer &&
      !this.selectedSessionId &&
      this.pendingPeerTrust === pending &&
      pending.generation === this.selectionGeneration &&
      !this.closed
    ) {
      this.waitingTrust = undefined;
      this.onPeerSessionStarted?.();
    }
    // The folders were this start's (a failed start keeps them for retry).
    if (result?.sessionId && onMachine && this.newChatFolders === folders) this.newChatFolders = undefined;
    // Startup picks are one-shot defaults: consume only after session/new succeeds, so a failed start
    // retries with the same picks. The inherited cwd keeps its first-chat behavior for local starts.
    // A peer's explicit folder is remote, so it leaves with the startup peer.
    if (result?.sessionId) {
      this.host = {
        ...this.host,
        ...(cwd && !peer && !this.host.peer ? {} : { cwd: undefined }),
        harness: undefined,
        model: undefined,
        peer: undefined,
      };
    }
    return result?.sessionId ? String(result.sessionId) : undefined;
  }
  /// Fences delayed Trust answers/replays when selection changes before the next snapshot paints.
  get trustGeneration(): number {
    return this.selectionGeneration;
  }
  /// Where `sessionId` runs, for the perf watch's spans: Cloud by its summary's host kind, another
  /// machine by host or a page not on this Mac's acpmux, else this Mac.
  private perfTransport(sessionId: string | undefined): PerfTransport {
    const summary = sessionId && this.summary?.sessionId === sessionId ? this.summary : undefined;
    if (hostKind(summary?.hostKind) === "cloud") return "cloud";
    return text(summary?.host) || !this.localOrigin ? "remote" : "local";
  }

  /// The per-send span's facts (perf.ts `markSend`), asked only while measuring.
  private perfSendInfo(sessionId: string | undefined, rowId: string) {
    let users = 0;
    for (const row of this.rows.values()) if (row.kind === "user" && row.id !== rowId) users += 1;
    return { rowId, transport: this.perfTransport(sessionId), freshChat: users === 0, rows: this.rows.size };
  }

  /// The shown session, for a harness switch: whether it is empty (a pick back to its harness reuses
  /// it), its harness, mode and options, and its folder when local (a cloud or peer folder is not
  /// one acpmux can start in here).
  shownSession(): ReturnType<SwitchPort["shown"]> {
    const sessionId = this.selectedSessionId;
    if (!sessionId) return undefined;
    const summary = this.summary?.sessionId === sessionId ? this.summary : undefined;
    const turns = Number(summary?.turnCount ?? 0);
    const local = hostKind(summary?.hostKind) !== "cloud" && !text(summary?.host);
    return {
      sessionId,
      harness: typeof summary?.harness === "string" ? summary.harness : undefined,
      ...(typeof summary?.model === "string" && summary.model ? { model: summary.model } : {}),
      ...(typeof summary?.modes?.currentModeId === "string" ? { modeId: summary.modes.currentModeId } : {}),
      empty: this.rows.size === 0 && this.queue.length === 0 && turns === 0 && !this.turnOpen,
      ...(local && typeof summary?.cwd === "string" && summary.cwd ? { cwd: summary.cwd } : {}),
      ...(Array.isArray(summary?.configOptions) ? { configOptions: summary.configOptions } : {}),
    };
  }
  /// Whether `sessionId` is the chat on screen and attached, once a switch's hold lets it draw, so
  /// an action reading the drawn chat (Stop, Fork) reaches it and never the previous chat.
  async shownAndAttached(sessionId: string): Promise<boolean> {
    // ends: each pass waits out a hold; every hold ends by its limit (holdSnapshots' timer) or on close
    while (this.snapshotHold && this.shownSessionId !== this.selectedSessionId) await this.snapshotHold.released;
    return (
      this.selectedSessionId === sessionId && this.actingSessionId === sessionId && this.attachedSession() === sessionId
    );
  }
  /// The selected chat's attach supplied a matching summary for this selection generation. A stale
  /// or malformed attach could otherwise make `select()` resolve with only its requested id.
  attachedSession(): string | undefined {
    return this.attachedGeneration === this.selectionGeneration && this.summary?.sessionId === this.selectedSessionId
      ? this.selectedSessionId
      : undefined;
  }
  /// A turn is running in the shown session.
  turnRunning(): boolean {
    return this.turnOpen || this.summaryRuns(this.summary);
  }
  /// Stops showing the selected session while a harness switch draws its new chat. The session
  /// keeps running in acpmux; only this client's attach ends.
  leave(): void {
    const previous = this.selectedSessionId;
    const pendingPeer = this.pendingPeerTrust?.peer || this.refusedPeerTrust?.peer;
    if (!previous && !pendingPeer) return;
    if (this.purgingSessionId === previous) this.purgingSessionId = undefined;
    if (this.purgedSessionId === previous) this.purgedSessionId = undefined;
    this.pendingPeerTrust = undefined;
    this.refusedPeerTrust = undefined;
    this.selectedSessionId = undefined;
    this.selectionGeneration += 1;
    this.cursor = undefined;
    this.onScreen = undefined;
    this.sentSeen = undefined;
    this.resetSessionState("leave");
    this.emit();
    if (previous) void this.typed("_acpmux/detach", { sessionId: previous }).catch(() => undefined);
  }
  /// Ends a session a superseded harness switch started and nobody used.
  discard(sessionId: string): void {
    if (sessionId === this.selectedSessionId) return;
    void this.request("_acpmux/kill", { sessionId, purge: true }).catch(() => undefined);
  }
  /// Reads `sessionId`'s newest page ahead of an open, so a switch draws from memory on landing
  /// (tailCache.ts ``rememberReadAhead``). For a likely press: a row hover, the host's
  /// `chat.prefetch`. Read-only (`_acpmux/events`, no attach, nothing marked seen); never awaited by a drawing caller.
  prefetch(sessionId: string): void {
    this.queueReadAhead([sessionId], true);
  }

  /// The sidebar pointer is on `sessionId`'s row (undefined: none), forwarded by the host's
  /// `chat.prefetch` with `hover`. Once it rests (hoverPrefetch.ts), the chat is read ahead and its
  /// tail handed to the app host, so the click's tab (another page) draws from `chat.tail.get`.
  hoverPrefetch(sessionId: string | undefined, options: HoverOptions = {}): void {
    this.hoverReads.hover(sessionId, options);
  }
  private hoverReads = new HoverPrefetch((sessionId) => this.prefetchForHost(sessionId));
  /// Chats whose next read ahead goes to the host (a rested hover), at most HOVER_RECENT. An entry
  /// leaves when its read ends, read or not (`pumpReadAhead`), and on close.
  private shareOnRead = new Set<string>();
  private prefetchForHost(sessionId: string): void {
    if (this.closed || sessionId === this.selectedSessionId) return;
    this.shareOnRead.delete(sessionId);
    this.shareOnRead.add(sessionId);
    // ends: each pass deletes the oldest key, shrinking the map to HOVER_RECENT
    while (this.shareOnRead.size > HOVER_RECENT) this.shareOnRead.delete(this.shareOnRead.keys().next().value!);
    this.queueReadAhead([sessionId], true);
    // Nothing to read: this page holds a tail it counts as current, so that goes to the host, which
    // keeps it only over an older one (`shareReadAhead`).
    if (!this.readingAhead.has(sessionId) && !this.readAheadQueue.includes(sessionId)) {
      this.shareOnRead.delete(sessionId);
      shareReadAhead(sessionId);
    }
  }

  /// Chats read ahead, by when their read went out.
  private readAheadAt = new Map<string, number>();
  /// Chats read ahead, by the row's `transcriptSeq` at read time. acpmux moves it only for transcript
  /// records, so bookkeeping-only row moves (`agent_start_waiting` every 10 s, usage, git, process
  /// counts) don't re-read. Any other value, lower too (peer restored to an older log), is a change.
  /// Absent on an older peer acpmux: `updatedAt` decides.
  private readAheadSeq = new Map<string, number>();
  /// Chats read ahead, by how far the kept tail's read went and its chat (`createdAt`, machine): the
  /// next read asks only for what came after.
  private readAheadThrough = new Map<string, { through: number; createdAt: unknown; peer: unknown }>();
  /// Chats whose read ahead returned no drawable record, by the row's `transcriptSeq` when asked (a
  /// pending agent start logging only `agent_start_waiting`, a log of raw harness lines). The
  /// `!keptTail` test re-read them every 5 s while their row moved, and acpmux walked the log each
  /// time (Leo, 2026-11-19: "audit
  /// claude desktop's ram cpu gpu usage network usage"). Read again only once the transcript moves.
  private readAheadNothing = new Map<string, number>();
  /// Reads out now, by chat, so a switch can wait on one briefly.
  private readingAhead = new Map<string, Promise<void>>();
  /// Chats waiting for a read, the next one first.
  private readAheadQueue: string[] = [];
  private readAheadTimer?: ReturnType<typeof setTimeout>;
  /// The idle read ahead came due while hidden: it runs once the page shows (`showChanged`).
  private readAheadOwed = false;

  /// A chat acpmux purged: drop its read ahead. Kept, closed chats stayed in `readAheadAt` and
  /// `readAheadSeq` for the pane's life (test/state-growth.test.ts, session-churn). A read still out
  /// drops its page (`readAhead` keeps a tail only for a listed row).
  private forgetReadAhead(sessionId: string): void {
    this.readAheadAt.delete(sessionId);
    this.readAheadSeq.delete(sessionId);
    this.readAheadThrough.delete(sessionId);
    this.readAheadNothing.delete(sessionId);
    this.shareOnRead.delete(sessionId);
    if (this.readAheadQueue.includes(sessionId))
      this.readAheadQueue = this.readAheadQueue.filter((queued) => queued !== sessionId);
  }

  /// Reads the list's most recent chats ahead once the pane is idle for `delayMs`. A hidden page
  /// reads nothing: every workspace's pages read the same chats, so N hidden pages read each N times
  /// for a switch only the shown page takes (Leo, 2026-11-18:
  /// "And other general perf"). It runs on show. A hover or host prefetch (`queueReadAhead` with `first`) still reads at once.
  private scheduleReadAhead(delayMs: number): void {
    if (this.closed || this.readAheadTimer !== undefined) return;
    if (!pageShown()) {
      this.readAheadOwed = true;
      return;
    }
    this.readAheadTimer = setTimeout(() => {
      this.readAheadTimer = undefined;
      if (!pageShown()) {
        this.readAheadOwed = true;
        return;
      }
      const recent = [...this.sessions]
        .filter((session) => this.isBackgroundReadAheadEligible(session))
        .sort((a, b) => Number(b.updatedAt ?? 0) - Number(a.updatedAt ?? 0))
        .slice(0, READ_AHEAD_RECENT)
        .map((session) => session.sessionId);
      this.queueReadAhead(recent, false);
    }, delayMs);
  }

  /// Background (non-hover) read-ahead stays local to this pane's host and skips spawned subagent
  /// sessions so a fleet of remote agents does not generate continuous cross-mesh `_acpmux/events`
  /// traffic. Explicit hover/host prefetch (`queueReadAhead(..., true)`) still reads any chat.
  private isBackgroundReadAheadEligible(session: Session): boolean {
    if (!session.sessionId || session.sessionId === this.selectedSessionId || session.coldArchive) return false;
    if (session.peer && session.peer !== this.host.peer) return false;
    if (session.spawnedBy) return false;
    return true;
  }

  /// Avoids arming a 600 ms timer and re-sorting the full session list on bookkeeping-only or
  /// mid-stream updates that `queueReadAhead` will immediately discard.
  private shouldRescheduleReadAhead(session: Session): boolean {
    if (!this.readAheadAt.has(session.sessionId) || !this.isBackgroundReadAheadEligible(session)) return false;
    if (session.status === "running") return false;
    const seq = transcriptSeq(session);
    const nothingAt = this.readAheadNothing.get(session.sessionId);
    if (nothingAt !== undefined && seq === nothingAt) return false;
    const seen = this.readAheadSeq.get(session.sessionId);
    if (seq !== undefined && seen !== undefined && seq === seen) return false;
    return true;
  }

  /// A chat whose log is in acpmux's cold archive: any log read brings it back (hub/cold_archive.rs),
  /// so only opening reads it, never a read ahead or hover (review of #39141: the 12 recent chats'
  /// reads undid Compress Chat on a page with no kept tails).
  private listedCold(sessionId: string): boolean {
    return Boolean(this.sessions.find((session) => session.sessionId === sessionId)?.coldArchive);
  }

  private queueReadAhead(sessionIds: string[], first: boolean): void {
    const now = Date.now();
    const wanted = sessionIds.filter((sessionId) => {
      if (!sessionId || sessionId === this.selectedSessionId || this.readingAhead.has(sessionId)) return false;
      if (this.listedCold(sessionId)) return false;
      // A chat this page opened keeps its own tail, which `rememberReadAhead` never replaces. One read
      // ahead before it was opened still had `readAheadAt`, so each transcript move re-read its whole
      // newest page (up to 256 KiB, `readAheadOn` has no read-ahead tail to add to) and dropped it.
      if (keptTail(sessionId) && !readAheadTail(sessionId)) return false;
      const nothingAt = this.readAheadNothing.get(sessionId);
      if (nothingAt !== undefined && nothingAt === transcriptSeq(this.sessions.find((s) => s.sessionId === sessionId)))
        return false;
      const readAt = this.readAheadAt.get(sessionId);
      // A chat this page opened keeps its own tail; one read ahead is re-read only when it ran on since,
      // and at most every READ_AHEAD_REFRESH_MS.
      if (readAt === undefined) return !keptTail(sessionId);
      if (now - readAt < READ_AHEAD_REFRESH_MS) return false;
      const listed = this.sessions.find((session) => session.sessionId === sessionId);
      // A running chat is re-read once its turn ends, not on each list change while streaming (dozens of
      // busy chats re-read 12 pages every few seconds). The attach a switch sends lays the turn over
      // the stale tail. A hover (`first`) still reads it.
      if (!first && listed?.status === "running" && keptTail(sessionId)) return false;
      const seq = transcriptSeq(listed);
      const seen = this.readAheadSeq.get(sessionId);
      const ranOn = seq !== undefined && seen !== undefined ? seq !== seen : Number(listed?.updatedAt ?? 0) > readAt;
      return ranOn || !keptTail(sessionId);
    });
    const rest = this.readAheadQueue.filter((sessionId) => !wanted.includes(sessionId));
    this.readAheadQueue = first ? [...wanted, ...rest] : [...rest, ...wanted];
    this.pumpReadAhead();
  }

  private pumpReadAhead(): void {
    // ends: each pass shifts one chat off readAheadQueue
    while (!this.closed && this.readingAhead.size < READ_AHEAD_LANES && this.readAheadQueue.length > 0) {
      const sessionId = this.readAheadQueue.shift()!;
      if (sessionId === this.selectedSessionId || this.listedCold(sessionId)) continue;
      const read = this.readAhead(sessionId)
        .catch(() => undefined)
        .finally(() => {
          this.readingAhead.delete(sessionId);
          this.shareOnRead.delete(sessionId);
          // Its tail may be new: what was folded ahead from the old one is folded again.
          this.warmedRows.delete(sessionId);
          this.pumpReadAhead();
          this.scheduleWarm();
        });
      this.readingAhead.set(sessionId, read);
    }
  }

  /// The kinds a read ahead asks for: an attach's, with preset approval cards as at attach: local
  /// acpmux only (a remote one takes 8 kinds).
  private readAheadKinds(): string[] {
    return [
      "transcript",
      COMMANDS_KIND,
      USAGE_KIND,
      CONFIG_KIND,
      BOOKMARKS_KIND,
      ...SECRET_KINDS,
      ...(this.localOrigin ? PRESET_APPROVAL_KINDS : []),
    ];
  }

  /// One read ahead: the chat's newest page, same kinds and bound as an attach, kept as a tail. The
  /// first partial turn's opener is prepared here, off the click path, so the cached frame has the
  /// attach's turn boundaries. Pending asks still come from the attach. An already-read chat reads
  /// only what came after (`readAheadOn`).
  private async readAhead(sessionId: string): Promise<void> {
    if (this.socket?.readyState !== WebSocket.OPEN) return;
    const connection = this.socket;
    this.readAheadAt.set(sessionId, Date.now());
    // The session and machine its row names when asked: a page read while the row changed is of the
    // session before, so it isn't kept under the new row.
    const asked = this.sessions.find((session) => session.sessionId === sessionId);
    const askedSeq = transcriptSeq(asked);
    const read = this.readAheadThrough.get(sessionId);
    const seen = this.readAheadSeq.get(sessionId);
    if (
      read &&
      read.createdAt === asked?.createdAt &&
      read.peer === asked?.peer &&
      // A log that went back (peer restored from an older copy) or jumped past a full page
      // (`KEPT_EVENTS`) skips the forward delta (which would hit `hasMore: true` and be discarded).
      (askedSeq === undefined ||
        ((seen === undefined || askedSeq >= seen) && askedSeq - read.through <= KEPT_EVENTS)) &&
      (await this.readAheadOn(sessionId, connection, asked, askedSeq, read.through))
    )
      return;
    const result = await this.typed("_acpmux/events", {
      sessionId,
      beforeSeq: Number.MAX_SAFE_INTEGER,
      limit: KEPT_EVENTS,
      maxBytes: OPEN_PAGE_BYTES,
      kinds: this.readAheadKinds(),
    });
    // The chat was opened meanwhile: its attach holds the newer read.
    if (this.closed || this.socket !== connection || sessionId === this.selectedSessionId) return;
    const page = records(result?.events);
    if (page.length === 0) {
      // Nothing to keep: asked again only once its transcript moves (`readAheadNothing`).
      if (askedSeq !== undefined) this.readAheadNothing.set(sessionId, askedSeq);
      return;
    }
    this.readAheadNothing.delete(sessionId);
    const oldest = Math.min(...page.map((event) => event.seq));
    const turnOpener = await this.fetchTurnOpener(sessionId, page, result?.hasMore === true);
    // The opener read may finish after an open or machine/generation change; it must not publish
    // that stale preparation over the new chat or the new machine's journal.
    if (this.closed || this.socket !== connection || sessionId === this.selectedSessionId) return;
    const listed = this.sessions.find((session) => session.sessionId === sessionId);
    if (listed?.peer !== asked?.peer || listed?.createdAt !== asked?.createdAt) return;
    rememberReadAhead(sessionId, {
      events: page,
      summary: listed ? { ...listed } : undefined,
      turnOpener,
      historyExhausted: result?.hasMore === false,
      queue: [],
      configSeq: 0,
      usageFromSeq: result?.hasMore === true ? oldest : 0,
    });
    this.readAheadKept(sessionId, asked, askedSeq, result, page);
  }

  /// A read ahead of a chat whose tail was read before, through `through`: only the records after
  /// it, added to that tail. Re-reading the newest page cost up to 128 KiB for a few new records; a
  /// busy fleet's shown pane re-read about 35 KB/s (the user's brief: "find which stream on :47811 carries about 1 MB/s to an idle app (full
  /// snapshots instead of deltas ...)"). False when the newest page is the read to make: the tail is
  /// gone (replaced by an open, or aged out) or more than one page came. A failed read throws and is
  /// asked whole next time.
  private async readAheadOn(
    sessionId: string,
    connection: WebSocket,
    asked: Session | undefined,
    askedSeq: number | undefined,
    through: number,
  ): Promise<boolean> {
    if (!readAheadTail(sessionId)?.events.length) return false;
    let result: any;
    try {
      result = await this.typed("_acpmux/events", {
        sessionId,
        afterSeq: through,
        limit: KEPT_EVENTS,
        maxBytes: OPEN_PAGE_BYTES,
        kinds: this.readAheadKinds(),
      });
    } catch (error) {
      this.readAheadThrough.delete(sessionId);
      throw error;
    }
    if (this.closed || this.socket !== connection || sessionId === this.selectedSessionId) return true;
    if (result?.hasMore === true) return false;
    const listed = this.sessions.find((session) => session.sessionId === sessionId);
    if (listed?.peer !== asked?.peer || listed?.createdAt !== asked?.createdAt) return true;
    const held = readAheadTail(sessionId);
    if (!held?.events.length) return false;
    const heldThrough = held.events.at(-1)!.seq;
    const added = records(result?.events).filter((event) => event.seq > heldThrough);
    const events = keptEvents([...held.events, ...added]);
    const cut = events[0] !== held.events[0];
    const turnOpener = cut ? await this.fetchTurnOpener(sessionId, events, true) : held.turnOpener;
    if (this.closed || this.socket !== connection || sessionId === this.selectedSessionId) return true;
    rememberReadAhead(sessionId, {
      ...held,
      events,
      summary: listed ? { ...listed } : held.summary,
      turnOpener,
      historyExhausted: cut ? false : held.historyExhausted,
      usageFromSeq: cut ? events[0]!.seq : held.usageFromSeq,
    });
    this.readAheadKept(sessionId, asked, askedSeq, result, events);
    return true;
  }

  /// A kept read ahead: how far it read, and its `transcriptSeq`.
  private readAheadKept(
    sessionId: string,
    asked: Session | undefined,
    askedSeq: number | undefined,
    result: any,
    events: EventRecord[],
  ): void {
    // How far the read went: acpmux's `pageThrough` (past records of kinds not asked for), else
    // `lastSeq`, else the newest kept record.
    const through = [result?.pageThrough, result?.lastSeq, events.at(-1)?.seq].find(
      (seq): seq is number => typeof seq === "number" && Number.isFinite(seq),
    );
    if (through === undefined) this.readAheadThrough.delete(sessionId);
    else this.readAheadThrough.set(sessionId, { through, createdAt: asked?.createdAt, peer: asked?.peer });
    // Only a kept read counts as read at `askedSeq`: a failed, empty or dropped one is asked again
    // on the next list change.
    if (askedSeq === undefined) this.readAheadSeq.delete(sessionId);
    else this.readAheadSeq.set(sessionId, askedSeq);
    // A rested hover asked for it: the click's tab is another page, which reads the host.
    if (this.shareOnRead.delete(sessionId)) shareReadAhead(sessionId);
  }

  /// acpmux serves `_acpmux/prewarm` to this connection: it lists the method and the connection is
  /// local. A remote-origin connection is never asked (acpmux refuses it).
  get startsOnSend(): boolean {
    // A chat on another machine (the host's remote wire): its `session/new` starts the chat there,
    // so nothing creates one before the first send (cx-k21v).
    return this.origin === "remote";
  }
  /// New Project: only this Mac's own daemon, and only one that supports it, makes the folder.
  get newProjectSupported(): boolean {
    return !this.host.peer && this.localOrigin && this.extensions.includes(PROJECT_NEW_METHOD);
  }
  /// acpmux makes folder `name` (or `name-2`...) in the projects folder with an empty trusted git
  /// repo; resolves with the folder.
  newProject(name: string): Promise<string> {
    return this.request(PROJECT_NEW_METHOD, { name }).then((reply: { cwd?: unknown } | undefined) => {
      if (typeof reply?.cwd !== "string" || !reply.cwd.startsWith("/"))
        throw new Error(translate("project.new.unavailable"));
      return reply.cwd;
    });
  }
  /// Auto (autoWhereModel.ts): asks this Mac's daemon where a new chat runs, and why. None when the
  /// daemon lacks `_acpmux/place_chat`: the chat runs here.
  get placeChat(): ((method: string, params: Record<string, unknown>) => Promise<unknown>) | undefined {
    if (this.host.peer || !this.localOrigin || !this.extensions.includes(PLACE_CHAT_METHOD)) return undefined;
    return (method, params) => this.request(method, params, 5000);
  }
  get prewarmSupported(): boolean {
    return !this.host.peer && this.localOrigin && this.extensions.includes(PREWARM_METHOD);
  }
  /// Hints acpmux's session pool that `harness` is likely next, in `cwd` if known. Never awaited;
  /// a refusal is ignored.
  prewarm(harness: string, cwd?: string): void {
    if (!this.prewarmSupported) return;
    const generation = this.selectionGeneration;
    const trustCancellation = this.trustCancellation;
    // A prewarm in a folder without a Trust answer asks early (nothing to re-run).
    void this.request(PREWARM_METHOD, cwd ? { harness, cwd } : { harness }).catch((error: unknown) => {
      if (generation === this.selectionGeneration && trustCancellation === this.trustCancellation)
        this.routeTrustRefusal(error);
    });
  }
  /// Folder for a new chat's bare start (`startSession` with none: the pane's inherited one);
  /// undefined when acpmux picks it or the chat starts on another machine.
  newChatCwd(): string | undefined {
    return this.startsOnSend ? undefined : this.host.cwd;
  }
  /// A seeded peer stays the destination until its first chat starts.
  newChatPeer(): string | undefined {
    const route = this.newChatTrustRoute;
    return route ? route.peer : this.host.peer;
  }
  /// Typing prewarm of a new chat (newChatPrewarm.ts): like `prewarm`, with no harness for acpmux's
  /// default. Silent: no Trust question while typing; the chat's own start asks at Enter.
  typingPrewarm(harness: string | undefined, cwd: string): void {
    if (!this.prewarmSupported) return;
    void this.request(PREWARM_METHOD, harness ? { harness, cwd } : { cwd }).catch(() => undefined);
  }
  /// Takes a typing prewarm back (prompt cleared, chat left unsent): its warm agent ends.
  releasePrewarm(harness: string | undefined, cwd: string): void {
    if (!this.prewarmSupported) return;
    void this.request(PREWARM_METHOD, {
      ...(harness ? { harness } : {}),
      cwd,
      release: true,
    }).catch(() => undefined);
  }
  /// acpmux's picker rule (`_acpmux/pick/next`, pick_rule.rs): the next pick for one change over
  /// `offers`. Undefined when acpmux predates it or could not be asked.
  nextPick(current: RulePick, change: RuleChange, offers: readonly RouteOffer[]): Promise<RuleOutcome | undefined> {
    return askNextPick(
      (method, params) => this.request(method, params as Record<string, unknown>),
      current,
      change,
      offers,
    );
  }
  /// The permission mode acpmux would start a new chat on `harness` in `cwd` with (cx-wx93i);
  /// undefined when it sets none, does not know, or predates the method.
  /// Rejects when it could not be asked: that is no answer.
  async startMode(harness: string, cwd?: string): Promise<StartMode | undefined> {
    const ticket = fullAccessTicket();
    try {
      const answer = (await this.request("_acpmux/start_mode", cwd ? { harness, cwd } : { harness })) as {
        harness?: unknown;
        modeId?: unknown;
        name?: unknown;
        level?: unknown;
        fullAccess?: unknown;
      } | null;
      // Read before any mode check: an answer naming no mode still says full access is managed off.
      rememberFullAccess(answer?.fullAccess, ticket);
      // Full access on a harness acpmux has not seen modes for (e.g. a first Codex chat): acpmux names
      // no mode and sets full-access once the harness reports. The chip names that mode now.
      if (answer?.modeId == null && answer?.level === "fullAccess") {
        const highest = highestMode(undefined, typeof answer.harness === "string" ? answer.harness : harness);
        return highest ? { modeId: highest.id, name: highest.name } : undefined;
      }
      if (typeof answer?.modeId !== "string" || !answer.modeId) return undefined;
      return {
        modeId: answer.modeId,
        ...(typeof answer.name === "string" && answer.name ? { name: answer.name } : {}),
      };
    } catch (error) {
      // acpmux refused (unknown harness, predates the method): it sets none. A request that never
      // reached it or whose socket closed answered nothing (startMode.ts keeps what it had), as does the
      // host refusing to relay (`data.origin: "native"`, e.g. a home folder outside relayed roots).
      // Only method-not-found means nothing is managed; other refusals may still manage full access.
      if (error instanceof AcpmuxRpcError && !refusedByHost(error)) {
        if (error.code === METHOD_NOT_FOUND) rememberFullAccess(undefined, ticket);
        return undefined;
      }
      throw error;
    }
  }
  /// Resumes `adopt` in this pane now (a chat whose folder was missing, after Choose Folder): same
  /// path as adopt on connect, so a trust refusal asks the question.
  async resume(adopt: AcpmuxAdopt): Promise<string | undefined> {
    await this.adoptChat(adopt);
    return this.adopted;
  }
  /** The session an adopt on connect resumed; the host keeps it as the tab's session. */
  adopted?: string;
  /** The chat the tab's recorded id only named (`chatNamedBy`: name or harness session id): the
   *  host keeps it as the tab's session, rebound to acpmux's id. Not an adopt. */
  rebound?: string;
  /** Called when this client adopts a chat as the tab's (`adopted`) after connect: a fork, Open
   *  Anyway, or an adopt retried after Trust. The host keeps it so restoring the tab reopens it. */
  onAdopted?: (sessionId: string) => void;
  private markAdopted(sessionId: string): void {
    this.adopted = sessionId;
    this.onAdopted?.(sessionId);
  }
  /// Resumes the outside chat the host named, once. A session that didn't adopt it (acpmux without
  /// adopt starts a fresh one) is removed and the pane says so. A socket dropping meanwhile fails the
  /// connect, so the host reconnects and adopts again (acpmux maps one chat to one session).
  private async adoptChat(adopt: AcpmuxAdopt): Promise<void> {
    this.host = { ...this.host, adopt: undefined };
    // A person who moved to another chat meanwhile keeps it shown.
    const pending: PendingAdopt = { adopt, generation: this.selectionGeneration, ...adoptOver() };
    // Every end but the kept chat is a failed start for whoever waits (`adoptStarting`). A run again
    // after Trust has its own pending adopt, and this one ends failed.
    try {
      await this.adoptPending(adopt, pending);
    } finally {
      pending.settle(false);
    }
  }
  /// `adoptChat`'s run for one pending adopt.
  private async adoptPending(adopt: AcpmuxAdopt, pending: PendingAdopt): Promise<void> {
    // Before the early draw the adopt's selection is a generation. After it, the adopted chat is the
    // selection: the pane's own second select of that chat (its store sub fell, `chatRows.fell`) moves
    // the generation and is no move of the person's. A pane that left the chat acpmux removed
    // (`left`) shows none, which is no move either.
    const moved = () => {
      if (this.closed) return true;
      if (!pending.shown) return pending.generation !== this.selectionGeneration;
      const selected = this.selectedSessionId;
      return selected !== pending.shown.sessionId && !(pending.left && selected === undefined);
    };
    // A fork is a new conversation and a watch answers at once: neither draws before its answer.
    if (adopt.ifLive !== "fork" && !adopt.watch) this.pendingAdopt = pending;
    let result: any;
    try {
      // After Trust the same chat is adopted again, unless the person moved on. Not fenced on the
      // selection: an early draw (`adoptShown`) selects the adopted chat itself, and `moved` reads
      // the generation that draw left.
      result = await this.newSession(
        newSessionParams({ adopt }),
        () => {
          if (!moved()) void this.adoptChat(adopt).catch(() => undefined);
        },
        undefined,
        undefined,
        undefined,
        false,
      );
    } catch (error) {
      if (this.pendingAdopt === pending) this.pendingAdopt = undefined;
      if (this.socket?.readyState !== WebSocket.OPEN) throw error;
      // The trust route asks about the folder; not a resume failure.
      if (trustRefusal(error)) return;
      if (error instanceof AcpmuxRpcError && error.reason === "adopt.live" && !adopt.ifLive) {
        // The person moved to another chat meanwhile: show nothing for this one.
        if (moved()) return;
        const live = liveDetails((error as { details?: unknown }).details);
        if (!adopt.watch && (await this.watchLive(adopt))) return;
        if (moved()) return;
        this.liveAdopt = { adopt, ...live };
        this.emit();
        return;
      }
      if (pending.shown) {
        // The chat drew before its start failed, and acpmux removed it: the pane leaves it and says
        // why. A person who moved on keeps their chat, with no notice in it.
        if (moved()) return;
        if (!pending.left) this.leave();
      }
      this.adoptFailed(errorMessage(error) || undefined);
      return;
    }
    if (this.pendingAdopt === pending) this.pendingAdopt = undefined;
    const sessionId = result?.sessionId ? String(result.sessionId) : undefined;
    // A fork is a new conversation with its own harness session, not the adopted one.
    if (sessionId && (adopt.ifLive === "fork" || adoptedBy(result, adopt))) {
      if (moved()) return;
      // The tab keeps it only once the pane shows it (a switch during attach keeps the other). A
      // chat drawn early is already selected: its own select answers, and no second attach runs.
      // An early select that failed (the chat did not read yet) is tried once more, now that its
      // harness is up.
      const early =
        pending.shown?.sessionId === sessionId ? await pending.shown.selected.catch(() => undefined) : undefined;
      if (early !== sessionId && moved()) return;
      const selected = early === sessionId ? early : await this.select(sessionId);
      if (selected === sessionId) {
        this.markAdopted(sessionId);
        pending.settle(true);
      }
      return;
    }
    if (sessionId) await this.request("_acpmux/kill", { sessionId, purge: true }).catch(() => undefined);
    // Moved on while the adopt ran (an answer `newSession` dropped has no id): no notice in their chat.
    if (moved()) return;
    this.adoptFailed(translate("notice.resumeUnsupported"));
  }
  /// The adopt in flight, for the early draw of its chat.
  private pendingAdopt?: PendingAdopt;
  /// The start of chat `sessionId`, when it is the chat an adopt in flight drew early: it resolves
  /// once the tab keeps the chat and rejects when the adopt ends any other way. Until then the host
  /// does not count the chat as this pane's and acpmux still sets it up, so a prompt or draft
  /// request for it waits on this. Undefined for any other chat, and once `session/new` answered.
  adoptStarting(sessionId: string | undefined): Promise<void> | undefined {
    const pending = this.pendingAdopt;
    return sessionId !== undefined && pending?.shown?.sessionId === sessionId ? pending.over : undefined;
  }
  /// acpmux wrote the adopted chat's past before its harness is up (`_acpmux/adopt_shown`, sent to
  /// the connection that adopts): the chat is selected now, so its rows draw while the harness
  /// starts, as a hibernated chat's do. `adoptChat` keeps it as the tab's once `session/new` answers.
  private adoptShown(params: unknown): void {
    const shown = params as { sessionId?: unknown; agentSessionId?: unknown } | undefined;
    const pending = this.pendingAdopt;
    if (!pending || pending.shown || this.closed) return;
    if (typeof shown?.sessionId !== "string" || shown.agentSessionId !== pending.adopt.agentSessionId) return;
    // The person moved to another chat meanwhile: it stays shown.
    if (pending.generation !== this.selectionGeneration) return;
    const selected = this.select(shown.sessionId);
    // `select` moved the generation in this call: the adopt goes on for that selection.
    pending.generation = this.selectionGeneration;
    pending.shown = { sessionId: shown.sessionId, selected };
    // A failed attach is `adoptChat`'s to report, when it awaits this select.
    selected.catch(() => undefined);
  }
  /// The chat acpmux refused to resume as another app still runs it (`adopt.live`), shown View Only:
  /// its transcript at once, following that app. "there's frequently nothing wrong with showing the
  /// same session but in two different places" (Leo, 2026-10-29). Asks nothing on open: Fork It and
  /// Open Anyway show only when a reply or take over is refused as live (`takeOver`). "the fact that
  /// it's asking me to fork while im inside an existing claude code chat is bad" (Leo, 2026-10-30).
  /// False when it cannot be watched (daemon or harness without watching): the choice shows alone.
  /// True also when the person moved on or the pane closed: nothing more shows.
  private async watchLive(adopt: AcpmuxAdopt): Promise<boolean> {
    const watch: AcpmuxAdopt = { harness: adopt.harness, agentSessionId: adopt.agentSessionId, watch: true };
    const generation = this.selectionGeneration;
    const moved = () => this.closed || generation !== this.selectionGeneration;
    let result: any;
    try {
      result = await this.request("session/new", newSessionParams({ adopt: watch }));
    } catch {
      return moved();
    }
    // A watch answered after the person moved on stays listed, like any chat opened then left. Never
    // removed here: acpmux answers with the watch it has, maybe another pane's.
    if (moved()) return true;
    const sessionId = result?.sessionId ? String(result.sessionId) : undefined;
    if (!sessionId) return false;
    if (!adoptedBy(result, watch)) {
      await this.request("_acpmux/kill", { sessionId, purge: true }).catch(() => undefined);
      return moved();
    }
    if ((await this.select(sessionId)) === sessionId) this.markAdopted(sessionId);
    return true;
  }
  /// Adopts the chat acpmux refused as live elsewhere anyway: `open` resumes it (two processes then
  /// write one conversation), `fork` starts a new chat from it. Once; a second click does nothing.
  async adoptLive(choice: "fork" | "open"): Promise<void> {
    const live = this.liveAdopt;
    if (!live) {
      // Same choice over a watched chat (reply or Take Over refused as live): fork or take over;
      // `adopted` names the chat the tab keeps.
      const sessionId = this.selectedSessionId;
      const generation = this.selectionGeneration;
      if (!sessionId || !(await this.takeOver(choice)) || choice !== "open") return;
      // Taken over while the person stayed on it: the tab keeps it.
      if (!this.closed && generation === this.selectionGeneration) this.markAdopted(sessionId);
      return;
    }
    if (choice === "fork" && !live.canFork) return;
    this.liveAdopt = undefined;
    this.emit();
    await this.adoptChat({ ...live.adopt, ifLive: choice });
  }
  /// This client's connection is gone (`close`): it shows nothing more.
  get isClosed(): boolean {
    return this.closed;
  }
  /// The shown chat `sessionId` has prompt `promptId`: its record, queue row, or a sent row the
  /// attach drew (a chat opened from acpmux's view holds rows, not every record).
  showsPrompt(sessionId: string, promptId: string): boolean {
    if (this.selectedSessionId !== sessionId) return false;
    if (this.queue.some((entry) => entry.id === promptId)) return true;
    if (
      this.events.some(
        (event) => (event.kind === "user_message" || event.kind === "queued") && event.msg?.promptId === promptId,
      )
    )
      return true;
    for (const row of this.rows.values())
      if (row.kind === "user" && row.promptId === promptId && !row.pending && !row.failed) return true;
    return false;
  }
  /// A prompt an earlier connection lost before acpmux took it (lostPrompt.ts): shown as its own row,
  /// on its way, until acpmux's record lands on that row or the wait gives up (`failLostPrompt`).
  /// Never a second copy: nothing when the chat already shows it or shows another chat.
  drawLostPrompt(sessionId: string, promptId: string, input: string, attachments: ComposerAttachment[]): boolean {
    if (this.closed || this.selectedSessionId !== sessionId || this.showsPrompt(sessionId, promptId)) return false;
    const rowId = `local-${promptId}`;
    // A Not sent row the host's store drew meanwhile (relaunch, restore) is the same prompt: that row
    // now says it is on its way, no second copy.
    if (this.rows.has(rowId) && !this.restoredUnsent.delete(promptId)) return true;
    this.failedPrompts.delete(rowId);
    const at = Date.now();
    const delivery: PromptDelivery = { state: "sending", promptId, sessionId, sentAt: at - PROMPT_PENDING_AFTER_MS };
    this.deliveries.get(promptId)?.timers.forEach(clearTimeout);
    this.deliveries.set(promptId, { delivery, rowId, timers: [] });
    // Drawn as its send drew it (`sentPromptShape`): a paste is the bubble's text, never a token.
    const { inline, text, pasted } = sentPromptShape(input, attachments, { dropped: () => false });
    this.promptRowKeys.set(promptId, rowId);
    this.optimisticPromptRows.set(promptId, rowId);
    this.optimisticPromptTexts.set(promptId, text);
    this.optimisticPromptInputs.set(promptId, input);
    if (attachments.length) this.optimisticPromptAttachments.set(promptId, attachments);
    if (inline) this.optimisticPromptParts.set(promptId, inline.parts);
    this.rows.set(rowId, {
      id: rowId,
      version: (this.rows.get(rowId)?.version ?? 0) + 1,
      at,
      kind: "user",
      text,
      ...(pasted.length ? { pasted } : {}),
      ...(inline ? { inlineParts: inline.parts } : {}),
      ...(attachments.length ? { images: attachedImages(attachments), retryAttachments: attachments } : {}),
      pending: true,
      delivery,
    });
    this.emit();
    return true;
  }
  /// A steer acpmux held for its turn (`steersOnStart`) then refused: its delivered bubble says so
  /// with Retry, like a failed send.
  private failStartSteer(promptId: string, message: string): void {
    const entry = this.deliveries.get(promptId);
    const row = entry ? this.rows.get(entry.rowId) : undefined;
    if (!entry || !row) return;
    const attachments = this.optimisticPromptAttachments.get(promptId) ?? [];
    const delivery = failedSteerDelivery(entry.delivery, message);
    entry.delivery = delivery;
    this.rows.set(entry.rowId, {
      ...row,
      pending: false,
      failed: true,
      error: failedSendText(new Error(message), false, attachments),
      delivery,
      version: row.version + 1,
    });
    this.failedPrompts.set(entry.rowId, {
      input: this.optimisticPromptInputs.get(promptId) ?? row.text ?? "",
      attachments,
      promptId,
    });
  }

  /// The lost prompt from `drawLostPrompt` never showed in acpmux's record: its row fails with
  /// Retry, which resends under the same prompt id (acpmux runs one once). False when no such row.
  failLostPrompt(promptId: string, error: unknown): boolean {
    // acpmux's own refusal of the outbox's resend, if any, over the guessed cause.
    const refused = this.resendRefusals.get(promptId);
    this.resendRefusals.delete(promptId);
    if (refused) error = resendRefusalError(refused);
    const entry = this.deliveries.get(promptId);
    const row = entry ? this.rows.get(entry.rowId) : undefined;
    if (!entry || !row || entry.delivery.state !== "sending") return false;
    const input = this.optimisticPromptInputs.get(promptId) ?? row.text ?? "";
    const attachments = this.optimisticPromptAttachments.get(promptId) ?? [];
    // The mapping stays until the row settles: acpmux's record may still come (the prompt waited
    // behind the turn) and lands on this row as the sent one, never a failed copy.
    const code = (error as { code?: unknown } | null)?.code;
    this.rows.set(entry.rowId, {
      ...row,
      pending: false,
      failed: true,
      error: failedSendText(error, false, attachments),
      version: row.version + 1,
    });
    this.failedPrompts.set(entry.rowId, { input, attachments, promptId });
    this.setDelivery(promptId, {
      state: "failed",
      failedAt: Date.now(),
      hop: "connection",
      ...(typeof code === "string" ? { code } : {}),
      error: error instanceof Error ? error.message : errorMessage(error),
    });
    this.emit();
    return true;
  }
  /// Whether the host's prompt journal keeps a prompt this connection lost (Swift
  /// `AgentPanePromptRelay`): only on a connection to this Mac's acpmux.
  private journalsPrompts(): boolean {
    return this.localOrigin;
  }
  /// The `awaitResent` waits with their chat: each settles false when this connection closes or the
  /// pane shows another chat.
  private resendWaits = new Map<() => void, string>();
  /// A prompt an earlier connection lost before acpmux took it (`lostPrompt.ts`), which the host's
  /// outbox sends again on this one: true once this chat shows it (its record, its queue row, or
  /// acpmux's acceptance); false when this pane shows (or moves to) another chat, this connection
  /// closes, acpmux refuses it for good, or nothing at all is heard of it for `timeoutMs`.
  /// `timeoutMs` is a quiet window, never a deadline on a send that progresses: each word of the
  /// outbox (`_cmux/prompt_resend`: sent, retrying after a "not now") opens a new one, and while
  /// the outbox has it on the wire unanswered the wait goes on up to `deliveryTiming.localFailMs`
  /// in all. Before, one fixed 10 s wait failed a prompt a loaded or just-restarted acpmux took
  /// late (Leo, 2026-11-25: "Not sent ... Failed: 11017 ms after sending"; 2026-11-24: "10s
  /// timeout for messages being sendsble is a shame. if it's making good progress, it shiukd be
  /// allowed to keep going?").
  /// `draw`: the prompt as it was sent, drawn meanwhile as its own row on its way (`drawLostPrompt`).
  awaitResent(
    sessionId: string,
    promptId: string,
    timeoutMs: number,
    draw?: { input: string; attachments: ComposerAttachment[] },
  ): Promise<boolean> {
    if (this.closed || this.selectedSessionId !== sessionId) return Promise.resolve(false);
    const shown = () => this.showsPrompt(sessionId, promptId);
    if (shown()) return Promise.resolve(true);
    if (draw) this.drawLostPrompt(sessionId, promptId, draw.input, draw.attachments);
    const started = Date.now();
    return new Promise((resolve) => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      /// The outbox has it on the wire unanswered (`sent`), or will resend (`retrying`).
      let working = false;
      const done = (landed: boolean) => {
        if (timer !== undefined) clearTimeout(timer);
        if (this.promptAccepts.get(promptId) === accept) this.promptAccepts.delete(promptId);
        if (this.promptResends.get(promptId) === heard) this.promptResends.delete(promptId);
        this.resendWaits.delete(gone);
        resolve(landed);
      };
      const arm = (ms: number) => {
        if (timer !== undefined) clearTimeout(timer);
        timer = setTimeout(quiet, Math.max(0, ms));
      };
      const quiet = () => {
        if (shown()) return done(true);
        // On the wire unanswered on an open connection: a loaded acpmux answers late, not "Not sent".
        const left = deliveryTiming.localFailMs - (Date.now() - started);
        if (working && left > 0) return arm(Math.min(timeoutMs, left));
        done(false);
      };
      // acpmux took it (`_acpmux/prompt_accepted`) before its echo: the row says so now.
      const accept = () => {
        if (this.setDelivery(promptId, { state: "delivered", acceptedAt: Date.now() })) this.emit();
        // acpmux has it: off disk now, not at its echo, so a relaunch between draws no second copy.
        this.unsentTaken(promptId);
        done(true);
      };
      const heard = (notice: PromptResendNotice) => {
        if (notice.state === "accepted") return accept();
        if (notice.state === "refused") {
          // acpmux's own words for Details (`failLostPrompt`), not a guessed timeout.
          this.resendRefusals.set(promptId, notice);
          return done(shown());
        }
        working = true;
        if (notice.state === "retrying") {
          // Still on its way: the row says it is slow, not failed.
          if (this.setDelivery(promptId, { slow: true })) this.emit();
          return arm((notice.retryInMs ?? 0) + timeoutMs);
        }
        arm(timeoutMs);
      };
      const gone = () => done(false);
      arm(timeoutMs);
      this.promptAccepts.set(promptId, accept);
      this.promptResends.set(promptId, heard);
      this.resendWaits.set(gone, sessionId);
    });
  }
  /// acpmux's refusal of a resent prompt (`_cmux/prompt_resend` `refused`), by prompt id, for the
  /// row `failLostPrompt` fails.
  private resendRefusals = new Map<string, PromptResendNotice>();
  /// Takes over the watched chat shown here (`_acpmux/watch_take_over`) so it runs the conversation.
  /// While the other app still runs it, acpmux refuses (`adopt.live`) and the pane offers Open Anyway
  /// and, for Claude Code, Fork It, which call this with `ifLive`.
  /// Resolves true once the chat runs it, false if it still only views.
  /// `waitWhileLive`: a reply's take over, which acpmux holds while another app runs the conversation
  /// (`hub/take_over_wait.rs`) instead of refusing it as live, so the person is never asked to choose.
  async takeOver(ifLive?: "fork" | "open", opts?: { waitWhileLive?: boolean }): Promise<boolean> {
    const sessionId = this.selectedSessionId;
    if (!sessionId) return false;
    // A terminal holds this chat's own conversation (`heldByTerminal`): one process at a time runs it, and only
    // the app can end the terminal's agent, so the app's Toggle Terminal and Chat takes it back (`heldTakeBack`).
    // The chat runs it once acpmux says so; while the app asks about a turn the terminal still runs, it does not.
    const own = this.summary?.sessionId === sessionId ? this.summary : undefined;
    const held = heldByTerminal(own);
    // A terminal of this app runs the conversation this chat follows (Claude Code, Codex: `terminalRunsHere`):
    // the app ends that terminal's agent, with the person's word for a turn that cuts, and the chat takes over
    // with no second process on the conversation. Any other watched conversation keeps acpmux's own take over.
    const here =
      !held && !ifLive && !!this.heldTakeBack && !!text(own?.watching) && !bridgedWatch(own)
        ? (await this.terminalRunsHere?.().catch(() => false)) === true
        : false;
    if (here && this.selectedSessionId !== sessionId) return false;
    if ((held || here) && !ifLive && this.heldTakeBack) {
      try {
        await this.heldTakeBack(sessionId);
      } catch (error) {
        // retry-prompt-ok: taking a conversation back from its terminal is the person's choice.
        this.transient(actionRefusal(error) ?? knownRefusalText(error) ?? translate("watch.takeOverFailed"), "error");
        return false;
      }
      return this.untilRuns(sessionId, HELD_TAKE_BACK_MS);
    }
    const live = this.liveTakeOverFor === sessionId ? this.liveTakeOver : undefined;
    if (ifLive && (!live || (ifLive === "fork" && !live.canFork))) return false;
    this.liveTakeOver = undefined;
    this.emit();
    // Fork It forks the watched conversation at once from its own id (like Continue in New Chat): a
    // fork taken over from a watch lives only in the daemon's memory until its first prompt, so a
    // restart between would lose it.
    const summary = this.summary?.sessionId === sessionId ? this.summary : undefined;
    const family = text(summary?.watching);
    const agentSessionId = text(summary?.agentSessionId);
    if (ifLive === "fork" && family && agentSessionId) {
      await this.adoptChat({ harness: family, agentSessionId, ifLive: "fork" });
      return true;
    }
    try {
      await this.request("_acpmux/watch_take_over", {
        sessionId,
        ...(ifLive ? { ifLive } : {}),
        ...(!ifLive && opts?.waitWhileLive ? { waitWhileLive: true } : {}),
      });
      return true;
    } catch (error) {
      if (error instanceof AcpmuxRpcError && error.reason === "adopt.live" && !ifLive) {
        this.liveTakeOver = liveDetails((error as { details?: unknown }).details);
        this.liveTakeOverFor = sessionId;
        this.emit();
        return false;
      }
      console.warn("agent pane: taking over the session failed", error);
      // retry-prompt-ok: taking over a session is the person's choice (it moves control of another's chat).
      this.transient(knownRefusalText(error) ?? translate("watch.takeOverFailed"), "error");
      return false;
    }
  }
  /// Asks the app for the conversation a terminal holds (set by the pane: `action.run` of Toggle Terminal and Chat
  /// with `mode: "chat"`). It rejects with the app's refusal. Unset (a test, no app): acpmux's own take over.
  heldTakeBack: ((sessionId: string) => Promise<unknown>) | undefined;
  /// Whether a terminal of this app runs the conversation the chat follows (set by the pane: the app's
  /// `pane.tabState` `terminalRuns`). Unset (a test, no app): none does.
  terminalRunsHere: (() => Promise<boolean>) | undefined;
  /// The waits of `untilRuns`, each asked again at every change (`emit`).
  private runWaits = new Set<() => void>();
  /// Resolves true once chat `sessionId`, shown here, runs its own conversation (it watches none), and false
  /// when the pane shows another chat, closes, or `ms` passed.
  private untilRuns(sessionId: string, ms: number): Promise<boolean> {
    return new Promise((resolve) => {
      const done = (runs: boolean) => {
        clearTimeout(timer);
        this.runWaits.delete(check);
        resolve(runs);
      };
      const check = () => {
        if (this.closed || this.selectedSessionId !== sessionId) return done(false);
        if (this.summary?.sessionId === sessionId && !this.summary.watching) done(true);
      };
      const timer = setTimeout(() => done(false), ms);
      this.runWaits.add(check);
      check();
    });
  }
  /// Continue in New Chat, View Only's way on (Leo 2026-10-19: viewing never blocks starting a
  /// session). Claude Code forks the watched conversation; Codex, unforkable while another app runs
  /// it, starts a new chat in its folder. The watched chat and original stay unwritten.
  async continueWatched(): Promise<void> {
    const summary = this.summary?.sessionId === this.selectedSessionId ? this.summary : undefined;
    const family = text(summary?.watching);
    if (!summary || !family) return;
    const agentSessionId = text(summary.agentSessionId);
    if (family === "claude" && agentSessionId) {
      await this.adoptChat({ harness: "claude", agentSessionId, ifLive: "fork" });
      return;
    }
    await this.create(text(summary.harness), text(summary.cwd));
  }
  /// Where click feedback goes (App.tsx: pane toasts, paneToasts.ts). Unset (a test, no pane): a
  /// transcript line.
  toastSink: ((text: string, kind?: "error") => void) | undefined;
  /// Feedback on a click or action tied to the moment, not the chat (a refused Stop, a failed
  /// take-over): a toast, never a transcript line. `kind: "error"` draws a failure.
  transient(text: string, kind?: "error"): void {
    // A closed client's late failure (a takeOver() failing after a reconnect replaced it) is about a
    // gone pane: neither the new pane's toasts nor a line.
    if (this.closed) return;
    if (this.toastSink) this.toastSink(text, kind);
    else this.notice(text);
  }
  /// Drops the "Not sent" lines refused held sends left (`sendFailureNotices`); whether any went.
  private clearSendFailureNotices(): boolean {
    let cleared = false;
    for (const id of this.sendFailureNotices) cleared = this.rows.delete(id) || cleared;
    this.sendFailureNotices.clear();
    return cleared;
  }
  /// A line in the shown transcript (a pick the agent refused); its row id, for `dismissNotice`.
  notice(text: string, id = noticeId("notice")): string {
    const at = Date.now();
    this.rows.set(id, { id, version: 1, at, kind: "notice", text });
    this.emit();
    return id;
  }
  /// The recap's ×: dismissed on this device, row removed. `key` is the pressed recap; the row goes
  /// only if it is that recap, not another chat's with the same seq.
  dismissRecap(rowId: string, key: string): void {
    rememberRecapDismissed(key);
    if (this.latestRecap?.recap?.key === key) this.latestRecap = { ...this.latestRecap, recap: undefined };
    if (rowId === SINCE_DIVIDER && this.since?.recap?.key === key) {
      this.since = { ...this.since, recap: undefined };
      this.placeSince();
      this.emit();
      return;
    }
    if (this.rows.get(rowId)?.recap?.key !== key) return;
    this.rows.delete(rowId);
    this.emit();
  }
  /// The chat's preset approval cards, folded from records (conversation/presetApproval.ts).
  private readonly presetApprovals = new PresetApprovalFold();
  /// First record naming each subagent id (`SubagentFold.namedIn`), kept across rebuilds past a cut,
  /// whose fold restarts and knows only later subagents; a full rebuild rereads it. A cut goes back to
  /// the first record of any subagent named on both sides (`rebuild`).
  private readonly subagentFirstSeen = new Map<string, number>();
  /// Newest record naming each subagent id: with `subagentFirstSeen`, tells whether one spans a
  /// shed's cut (`shedOlderHeld`) or only dropped records named it (`dropHeldRun`).
  private readonly subagentLastSeen = new Map<string, number>();
  /// Subagent views as a rebuild past a cut left them (`rebuild`), under the live fold's.
  private frozenSubagentViews: Record<string, AcpmuxRow[]> | undefined;
  private subagentViewsOf:
    | { frozen: Record<string, AcpmuxRow[]>; live: Record<string, AcpmuxRow[]>; merged: Record<string, AcpmuxRow[]> }
    | undefined;
  /// The snapshot's `subagentViews`: live fold's over those kept past a cut. Same record while
  /// neither changes, like `SubagentFold.views`.
  private publishedSubagentViews(): Record<string, AcpmuxRow[]> {
    const live = this.subagents.views();
    const frozen = this.frozenSubagentViews;
    if (!frozen) return live;
    const kept = this.subagentViewsOf;
    if (kept?.frozen === frozen && kept.live === live) return kept.merged;
    const merged = { ...frozen, ...live };
    this.subagentViewsOf = { frozen, live, merged };
    return merged;
  }
  /// Preset approval rows the fold removed (merged into an older card) since an older page's fold
  /// began; that fold must not restore them from its held rows (`foldOlder`).
  private readonly presetApprovalRemoved = new Set<string>();
  /// Applies a preset approval record to its preset and digest's cards: rows no longer standing for
  /// a card go; each card's row takes its ask and outcome. A row answered here keeps that outcome
  /// until the decision record arrives; an open one keeps its busy or error.
  private applyPresetApprovals(change: PresetApprovalChange): void {
    for (const id of change.removed) {
      this.rows.delete(id);
      // An older page's fold restores held rows unless named here.
      this.presetApprovalRemoved.add(id);
    }
    for (const card of change.cards) {
      const row = this.rows.get(card.rowId);
      const earlier = row?.presetApproval;
      const outcome = card.outcome ?? earlier?.outcome;
      const approval: PresetApproval = outcome
        ? { ask: card.ask, outcome }
        : {
            ask: card.ask,
            ...(earlier?.busy ? { busy: earlier.busy } : {}),
            ...(earlier?.error ? { error: earlier.error } : {}),
          };
      if (row && earlier && earlier.ask === card.ask && earlier.outcome === approval.outcome && row.at === card.at)
        continue;
      if (!row) {
        this.endAssistantSegment();
        this.streamingActivity = undefined;
      }
      this.presetApprovalRemoved.delete(card.rowId);
      // A new row sorts at its first request, not the record being reduced: a card split off by a late
      // decision goes where its request was (rows.current is then the decision's seq).
      const current = this.rows.current;
      if (!row) this.rows.current = card.seq;
      this.rows.set(card.rowId, {
        id: card.rowId,
        version: (row?.version ?? 0) + 1,
        at: card.at,
        kind: PRESET_APPROVAL,
        presetApproval: approval,
      });
      this.rows.current = current;
    }
  }
  private updatePresetApproval(rowId: string, change: (approval: PresetApproval) => PresetApproval): boolean {
    const row = this.rows.get(rowId);
    if (!row?.presetApproval) return false;
    this.rows.set(rowId, { ...row, version: row.version + 1, presetApproval: change(row.presetApproval) });
    return true;
  }
  /// Approve or Not now on a preset approval card: `_acpmux/presets {name, approveMode,
  /// approveDigest, sessionId}` on this chat's own connection, sent on click with no await before it
  /// (the host allows it only on the person's gesture). acpmux records the decision, closing the
  /// card; an accepted answer closes it at once. A refusal (preset changed, or host refused) keeps
  /// it open with acpmux's message.
  async answerPresetApproval(rowId: string, approve: boolean): Promise<void> {
    const sessionId = this.actingSessionId;
    const approval = this.rows.get(rowId)?.presetApproval;
    if (!sessionId || !approval || approval.outcome || approval.busy) return;
    const outcome: PresetApprovalOutcome = approve ? "approved" : "declined";
    const { preset, digest } = approval.ask;
    const sent = this.request("_acpmux/presets", {
      name: preset,
      approveMode: approve,
      approveDigest: digest,
      sessionId,
    });
    if (this.updatePresetApproval(rowId, (current) => presetApprovalSending(current, outcome))) this.emit();
    try {
      await sent;
      if (this.selectedSessionId !== sessionId) return;
      if (
        this.updatePresetApproval(rowId, (current) =>
          current.outcome ? current : presetApprovalClosed(current, outcome),
        )
      )
        this.emit();
    } catch (error) {
      if (this.selectedSessionId !== sessionId) return;
      const message = error instanceof Error ? error.message : String(error);
      if (
        this.updatePresetApproval(rowId, (current) =>
          current.outcome ? current : presetApprovalFailed(current, message),
        )
      )
        this.emit();
    }
  }
  /// Resolutions of memory offers whose `memory_offer` record is unread, by offer id.
  private readonly memoryEarly = new Map<string, unknown[]>();
  /// Settles an offer's row from a `memory_resolved` record or `memory_resolve` result; one for an
  /// undrawn offer waits. Returns whether a row changed.
  private settleMemoryRow(offerId: string, resolution: unknown): boolean {
    const id = memoryRowId(offerId);
    const row = this.rows.get(id);
    if (!row?.memory) {
      const early = this.memoryEarly.get(offerId) ?? [];
      early.push(resolution);
      this.memoryEarly.set(offerId, early);
      return false;
    }
    const memory = settleMemoryOffer(row.memory, resolution);
    if (memory === row.memory) return false;
    this.rows.set(id, { ...row, version: row.version + 1, memory });
    return true;
  }
  private updateMemoryRow(offerId: string, change: (memory: NonNullable<AcpmuxRow["memory"]>) => AcpmuxRow["memory"]) {
    const id = memoryRowId(offerId);
    const row = this.rows.get(id);
    if (!row?.memory) return;
    this.rows.set(id, { ...row, version: row.version + 1, memory: change(row.memory) });
    this.emit();
  }
  /// Accept or Dismiss on a memory offer's facts (`_acpmux/memory_resolve`): facts wait while the
  /// daemon writes the file, then settle from its answer (or its `memory_resolved` record). A failed
  /// write leaves them actionable with the daemon's message.
  async resolveMemory(offerId: string, accept: string[], dismiss: string[]): Promise<void> {
    const sessionId = this.selectedSessionId;
    const row = this.rows.get(memoryRowId(offerId));
    if (!sessionId || !row?.memory || (!accept.length && !dismiss.length)) return;
    const { file } = row.memory;
    const facts = [...accept, ...dismiss];
    this.updateMemoryRow(offerId, (memory) => memoryRequestStarted(memory, facts));
    try {
      // Facts go back verbatim: the daemon matches them against its offer.
      const result = await this.typed("_acpmux/memory_resolve", { sessionId, offerId, file, accept, dismiss });
      if (this.selectedSessionId !== sessionId) return;
      const answer = result && typeof result === "object" ? (result as Record<string, unknown>) : {};
      if (this.settleMemoryRow(offerId, { ...answer, offerId })) this.emit();
      // An answer that settled none of them (already settled elsewhere, or an empty answer) frees them.
      else this.updateMemoryRow(offerId, (memory) => memoryRequestFailed(memory, facts, ""));
    } catch (error) {
      if (this.selectedSessionId !== sessionId) return;
      const message = error instanceof Error ? error.message : String(error);
      this.updateMemoryRow(offerId, (memory) => memoryRequestFailed(memory, facts, message));
    }
  }
  /// Removes a line `notice` added (e.g. a lost prompt's "Not sent" the host sent after all).
  dismissNotice(id: string): void {
    if (this.rows.get(id)?.kind !== "notice") return;
    this.rows.delete(id);
    this.emit();
  }
  private adoptFailed(reason?: string): void {
    const at = Date.now();
    const id = noticeId("notice-adopt");
    this.rows.set(id, {
      id,
      version: 1,
      at,
      kind: "notice",
      text: reason ? translate("notice.resumeFailedReason", { reason }) : translate("notice.resumeFailed"),
    });
    this.emit();
  }
  /// Forks the open session (or `from`, its source chat) through the turn whose summary is
  /// `throughSeq`, and opens the fork. One at a time; a second click mid-fork does nothing. Failure
  /// is said in the transcript; a reader who opened another session stays there. `stay` keeps this
  /// chat open and only answers the fork, for its own tab (pane shows ForkPendingLine, whose Cancel
  /// is `cancelFork`). `"live"`: the chat as now, even mid-turn (Fork Conversation).
  async fork(throughSeq: number | "live", from?: string, stay = false): Promise<string | undefined> {
    if (!this.canFork || !this.actingSessionId || this.forking) return undefined;
    this.forking = true;
    this.forkCancelled = false;
    const generation = this.selectionGeneration;
    const sessionId = from ?? this.actingSessionId;
    const cancelToken = stay ? crypto.randomUUID() : undefined;
    if (stay) {
      this.forkPendingSince = Date.now();
      this.forkPendingFrom = sessionId;
      this.forkCancelToken = cancelToken;
      this.emit();
    }
    try {
      const boundary = throughSeq === "live" ? { sessionId, live: true } : { sessionId, throughSeq };
      const params = { ...boundary, ...this.forkRequestId(), ...(cancelToken ? { cancelToken } : {}) };
      const result = await this.request(FORK_OP, params);
      if (this.forkCancelled) {
        if (result?.sessionId) this.takeBackFork(String(result.sessionId));
        return undefined;
      }
      if (!result?.sessionId) return undefined;
      // A fork for its own tab names its source (`sessionId`), so the page reselecting meanwhile
      // (tab rebound, fallback) doesn't change where it opens.
      if (stay) {
        this.handOverForkTail(sessionId, result);
        return String(result.sessionId);
      }
      // A fork that would open here after the reader opened another chat opens nowhere: acpmux made it
      // anyway, so take it back rather than leave an unopened chat.
      if (generation !== this.selectionGeneration) {
        this.takeBackFork(String(result.sessionId));
        return undefined;
      }
      return await this.select(String(result.sessionId));
    } catch (error) {
      if (!this.forkCancelled && generation === this.selectionGeneration) {
        // Feedback on Fork is a toast, never a transcript row (review of #37629). Use the pane's own
        // reason if known (a worded refusal); acpmux's text goes to the log.
        const reason = knownRefusalText(error);
        if (!reason) console.warn("agent pane: fork failed", error);
        this.transient(
          reason ? translate("notice.forkFailedReason", { reason }) : translate("notice.forkFailed"),
          "error",
        );
      }
      return undefined;
    } finally {
      this.forking = false;
      this.forkCancelled = false;
      this.forkPendingFrom = undefined;
      this.forkCancelToken = undefined;
      if (this.forkPendingSince !== undefined) {
        this.forkPendingSince = undefined;
        this.emit();
      }
    }
  }
  /// Cancel on the pending fork: acpmux stops it by the token its request named, leaving nothing; one
  /// already made is taken back whole. Its answer opens nothing, and an answer with a fork takes it
  /// back (`takeBackFork`). "i shuold
  /// be able to cancel a fork probably" (Leo, 2026-11-06).
  cancelFork(): void {
    if (!this.forking || this.forkCancelled) return;
    this.forkCancelled = true;
    this.forkPendingSince = undefined;
    const cancelToken = this.forkCancelToken;
    if (cancelToken && this.forkPendingFrom) {
      void this.request("_acpmux/kill", { sessionId: this.forkPendingFrom, cancelFork: true, cancelToken }).catch(
        () => undefined,
      );
    }
    this.emit();
  }
  /// One id per click's fork: the same request resent (reconnect) gets the first fork, never a
  /// second chat (#50084).
  private forkRequestId(): { requestId?: string } {
    return this.features.has(FORK_REQUEST_FEATURE) ? { requestId: crypto.randomUUID() } : {};
  }
  /// Removes an unused fork: its chat and its agent's conversation copy (acpmux
  /// `hub/fork_cancel.rs`). Not awaited; the pane already returned to the chat.
  private takeBackFork(sessionId: string): void {
    void this.request("_acpmux/kill", { sessionId, purge: true, cancelFork: true }).catch(() => undefined);
  }
  /// Forks the open session through `throughSeq` (`live`: a working chat as now, as Fork
  /// Conversation does) and stays on it: New side chat's and `/side`'s copy, opened beside this chat
  /// by the host. The fork's rows go to the app host as its tail so the side chat draws them at once
  /// (forkTail.ts). One at a time, as `fork`. A fork made after the reader opened another chat is
  /// taken back: it would be tagged a side chat of one chat and opened beside another.
  async forkAside(throughSeq: number | "live"): Promise<string | undefined> {
    const sessionId = this.selectedSessionId;
    if (!this.canFork || !sessionId || this.forking) return undefined;
    this.forking = true;
    const generation = this.selectionGeneration;
    try {
      const boundary = throughSeq === "live" ? { sessionId, live: true } : { sessionId, throughSeq };
      const result = await this.request(FORK_OP, { ...boundary, ...this.forkRequestId() });
      if (!result?.sessionId) return undefined;
      if (generation !== this.selectionGeneration) {
        this.takeBackFork(String(result.sessionId));
        return undefined;
      }
      this.handOverForkTail(sessionId, result);
      return String(result.sessionId);
    } finally {
      this.forking = false;
    }
  }
  /// A pick of another harness's model (forkHold.ts; Leo 2026-11-11: "if i switch to a
  /// different model in a chat, it should just be able to seamlesly within the same pane do stuff
  /// and stop asking so much nonsense"): acpmux forks the open chat as now onto `harness`, started
  /// on `model` (caller sets effort after), history shown by reference and carried with the first
  /// prompt (`acp.session.fork {live, harness}`); this pane opens the fork in place, no review, no
  /// tab. Resolves the fork's id once selected; rejects with acpmux's reason, or if the reader opened
  /// another chat meanwhile (fork taken back), so the composer keeps the message.
  async forkTo(target: {
    harness?: string;
    model?: string;
    routeId?: string | null;
    stopTurn?: boolean;
  }): Promise<string> {
    const sessionId = this.actingSessionId;
    // l10n-allow: composer's promise only; never shown.
    if (!this.canFork || !sessionId) throw new Error("chat cannot fork");
    // l10n-allow: as above.
    if (this.forking) throw new Error("a fork is already running");
    this.forking = true;
    this.forkCancelled = false;
    const generation = this.selectionGeneration;
    const cancelToken = crypto.randomUUID();
    this.forkPendingSince = Date.now();
    this.forkPendingSwitch = true;
    this.forkPendingFrom = sessionId;
    this.forkCancelToken = cancelToken;
    this.emit();
    try {
      const result = await this.request(FORK_OP, {
        sessionId,
        live: true,
        ...(target.harness ? { harness: target.harness } : {}),
        ...(target.model ? { model: target.model } : {}),
        ...(target.routeId !== undefined ? { routeId: target.routeId } : {}),
        ...this.forkRequestId(),
        cancelToken,
      });
      if (this.forkCancelled) {
        if (result?.sessionId) this.takeBackFork(String(result.sessionId));
        // l10n-allow: composer's promise only; never shown.
        throw new Error("fork cancelled");
      }
      const forked = typeof result?.sessionId === "string" ? result.sessionId : "";
      // l10n-allow: as above.
      if (!forked) throw new Error("the fork made no chat");
      if (generation !== this.selectionGeneration) {
        this.takeBackFork(forked);
        // l10n-allow: as above.
        throw new Error("another chat was opened");
      }
      this.handOverForkTail(sessionId, result, true);
      // Still the chat shown: its own turn would keep running behind the fork.
      // The fork opens whether or not the Stop could be sent.
      if (target.stopTurn && this.turnRunning())
        await this.cancel().catch((error: unknown) => console.warn("agent pane: stop behind a fork", error));
      this.forking = false;
      this.forkPendingFrom = undefined;
      this.forkCancelToken = undefined;
      await this.select(forked);
      // l10n-allow: as above.
      if (this.selectedSessionId !== forked) throw new Error("the fork did not open");
      return forked;
    } finally {
      this.forking = false;
      this.forkCancelled = false;
      this.forkPendingSwitch = false;
      this.forkPendingFrom = undefined;
      this.forkCancelToken = undefined;
      if (this.forkPendingSince !== undefined) {
        this.forkPendingSince = undefined;
        this.emit();
      }
    }
  }
  /// Fork with <model>… or <mode>… on a subagent's composer chips (subagents/SubagentForkChips.tsx;
  /// Leo 2026-11-22: "does it make sense to be able to reveal the fork or whatever switching model
  /// behaviour for it?"): acpmux forks the subagent's own context as now into its own chat on
  /// `model` or `mode` (`acp.session.fork {sessionId, subagentId, live}`), linked via `forkOf`. Chat
  /// and subagent go on unchanged. Answers the fork's id for a tab; rejects with acpmux's reason.
  async forkSubagent(target: { subagentId: string; model?: string; harness?: string; mode?: string }): Promise<string> {
    const sessionId = this.actingSessionId;
    // l10n-allow: developer error; the caller shows notice.forkFailed.
    if (!this.canFork || !sessionId || this.capabilities?.has(SUBAGENT_FORK_CAPABILITY) !== true)
      // l10n-allow: an internal protocol error, not shown
      throw new Error("acpmux cannot fork a subagent");
    // l10n-allow: as above.
    if (this.forking) throw new Error("a fork is already running");
    this.forking = true;
    try {
      const result = await this.request(FORK_OP, {
        sessionId,
        subagentId: target.subagentId,
        live: true,
        ...(target.model ? { model: target.model } : {}),
        ...(target.harness ? { harness: target.harness } : {}),
        ...(target.mode ? { mode: target.mode } : {}),
      });
      const forked = typeof result?.sessionId === "string" ? result.sessionId : "";
      // l10n-allow: as above.
      if (!forked) throw new Error("the fork made no chat");
      return forked;
    } finally {
      this.forking = false;
    }
  }
  /// New side chat and `/side [prompt]` for a chat on a machine that opens side chats there
  /// (`sideChatOnMachine`): that machine forks the chat through `throughSeq` (`live`: as now), tags
  /// the fork a side chat and sends `prompt`, in one call, running in the chat's folder (app's
  /// RemoteAcpmuxWire, cmux-tui agent_session_side.rs). Answers its id, which the host opens beside
  /// the chat, and `notSent`: why that acpmux did not take `prompt`.
  async sideChatOnMachine(
    throughSeq: number | "live",
    prompt?: string,
  ): Promise<{ sessionId: string; notSent?: string } | undefined> {
    const sessionId = this.selectedSessionId;
    if (!this.features.has(SIDE_CHAT_FEATURE) || !sessionId || this.forking) return undefined;
    this.forking = true;
    try {
      const boundary = throughSeq === "live" ? { live: true } : { throughSeq };
      const result = await this.request("_acpmux/side_chat", {
        sessionId,
        ...boundary,
        ...(prompt ? { prompt } : {}),
      });
      if (typeof result?.sessionId !== "string" || !result.sessionId) return undefined;
      const notSent = typeof result.notSent === "string" ? { notSent: result.notSent } : {};
      return { sessionId: result.sessionId, ...notSent };
    } finally {
      this.forking = false;
    }
  }
  /// Removes a side chat's fork that never opened: its chat and conversation copy.
  takeBackSide(sessionId: string): void {
    this.takeBackFork(sessionId);
  }
  /// `/btw <question>`: acpmux starts a read-only side session about the open chat on a fast model,
  /// asks it `question` and answers with its id at once (`_acpmux/btw`). The chat is untouched, so it
  /// works mid-turn. Rejects with acpmux's message on refusal.
  /// `sessionId`: Needs you's Ask about this names the asking chat (acpmux hub/btw.rs); the relay
  /// sends it only for a chat in the pane's scope (AcpmuxPaneMethods.sessionScoped) and on a click,
  /// and the reply's session joins the scope so the host may open it beside the chat (`chat.sideChat`).
  async btw(question: string, sessionId = this.actingSessionId, targetHarness?: string): Promise<string> {
    if (!sessionId) throw new Error(translate("error.notOpen"));
    const result = await this.request(SIDE_SESSION_METHOD, {
      sessionId,
      question,
      ...(targetHarness ? { targetHarness } : {}),
    });
    // No id: the caller says the side session did not start, with no reason.
    if (typeof result?.sessionId !== "string" || !result.sessionId) throw new Error("");
    return result.sessionId;
  }
  /// A Cloud chat's machine answers `/btw` inline itself (`btw_inline`, RemoteAcpmuxWire).
  get answersBtwInline(): boolean {
    return this.features.has(BTW_INLINE_HERE);
  }
  /// `/btw <question>` answered inline on the chat's machine (`_acpmux/btw` with `inline`, via its
  /// daemon's `agent-session-btw`): returns the answer text. The chat is untouched.
  async btwInlineHere(question: string, sessionId = this.actingSessionId): Promise<string> {
    if (!sessionId) throw new Error(translate("error.notOpen"));
    const result = await this.request(SIDE_SESSION_METHOD, { sessionId, question, inline: true });
    if (typeof result?.text !== "string" || !result.text.trim()) throw new Error("");
    return result.text;
  }
  /// One-shot cross-harness guest reply: the daemon makes a fresh read-only side session with
  /// bounded transcript context, returns its answer, and removes the session.
  async btwInline(question: string, targetHarness: string, sessionId = this.actingSessionId): Promise<string> {
    if (!sessionId) throw new Error(translate("error.notOpen"));
    const result = await this.request(SIDE_SESSION_METHOD, {
      sessionId,
      question,
      targetHarness,
      inline: true,
    });
    if (typeof result?.text !== "string" || !result.text.trim()) throw new Error("");
    return result.text;
  }
  /// This machine's agent spend for History > Costs (`_acpmux/ledger`, ledger/ledgerModel.ts), read
  /// from acpmux's ledger index, not a log scan. An older acpmux answers method not found.
  async ledger(params: Record<string, unknown>): Promise<unknown> {
    return this.request("_acpmux/ledger", params, 15_000);
  }
  /// Team agent spend for History > Team (`_acpmux/team_audit`, teamAudit/teamAuditModel.ts):
  /// acpmux reads cmux-platform with its sign-in. An older acpmux answers method not found.
  async teamAudit(params: Record<string, unknown>): Promise<unknown> {
    return this.request("_acpmux/team_audit", params, 45_000);
  }
  /// RFD 0170's team directory (`_acpmux/team/navigator`, `_acpmux/team/pick`,
  /// `_acpmux/team/session_info`, acpmux server/team_directory.rs): each answer is the
  /// cmux-team-messaging view, built and permission-filtered in Rust; the pane only draws it
  /// (teamDirectory/TeamDirectoryScreen.tsx). Off while `meshRelay.teamMessaging` is off.
  async teamDirectory(
    method: "navigator" | "pick" | "session_info",
    params: Record<string, unknown>,
  ): Promise<unknown> {
    return this.request(`_acpmux/team/${method}`, params, 15_000);
  }
  /// Every ask awaiting the person across agents and machines, for History > Waiting on you
  /// (`_acpmux/review_queue`, queue/queueModel.ts).
  async reviewQueue(params: Record<string, unknown> = {}): Promise<unknown> {
    return this.request("_acpmux/review_queue", params, 15_000);
  }
  /// A pull request item's Accept or Request changes (`_acpmux/review_verdict`), sent on click or
  /// key with no await before it: the relay takes a verdict only on a gesture.
  async reviewVerdict(params: Record<string, unknown>): Promise<unknown> {
    return this.request("_acpmux/review_verdict", params, 15_000);
  }
  /// One page of the approvals audit trail (`_acpmux/audit`): `{entries, next?}`.
  async audit(params: Record<string, unknown> = {}): Promise<unknown> {
    return this.request("_acpmux/audit", params, 15_000);
  }
  /// A chat's recorded turn timings for the inspector's Timing tab (`_acpmux/history`, acpmux
  /// hub/history_timing.rs); read only when the tab opens, latest 100 turns.
  async inspectorHistory(sessionId: string): Promise<InspectorHistory> {
    return this.request("_acpmux/history", { sessionId, limit: 100 }, 15_000);
  }
  /// The chat's effective prompt context for the Context screen (`_acpmux/context`, acpmux
  /// context_inventory.rs): what cmux adds in full, the harness's own parts as counts.
  async contextInventory(sessionId = this.actingSessionId): Promise<unknown> {
    if (!sessionId) throw new Error(translate("error.notOpen"));
    return this.request("_acpmux/context", { sessionId });
  }
  /// Saves (or with `text: null` removes) guidance new chats get, for every chat (`user`) or this
  /// folder's (`project`), and answers with the resulting inventory (`_acpmux/context_override`).
  /// Sent on Save click with no await before it: the relay takes it only on a gesture.
  async setContextOverride(
    change: { scope: "user" | "project"; text: string | null; partId?: string },
    sessionId = this.actingSessionId,
  ): Promise<unknown> {
    if (!sessionId) throw new Error(translate("error.notOpen"));
    return this.request("_acpmux/context_override", { sessionId, ...change });
  }
  async setModel(modelId: string): Promise<void> {
    if (this.actingSessionId) await this.request("session/set_model", { sessionId: this.actingSessionId, modelId });
  }
  /// `ticket`: a gesture ticket from a held pick (pane-native transport, `transport.gesture`); sent
  /// as `_meta.cmuxGesture`, stripped by the host before acpmux.
  async setMode(modeId: string, ticket?: string): Promise<void> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return;
    const generation = this.selectionGeneration;
    const result = await this.request("session/set_mode", { sessionId, modeId, ...gestureMeta(ticket) });
    // A cmux permission pick returns the saved policy, not a change of OpenCode agent.
    if (generation !== this.selectionGeneration || sessionId !== this.selectedSessionId) return;
    const policy = openCodePolicy(modeId);
    if (!policy) return;
    const enforcement = sessionEnforcement(result?.enforcement);
    if (enforcement?.policy !== policy || result?.enforcement?.openCodeAccess !== true) {
      // l10n-allow: protocol diagnostic for an invalid session/set_mode reply.
      throw new Error("OpenCode permission change was not confirmed");
    }
    this.summary = { ...this.summary, enforcement };
    this.emit();
  }
  /// A Cloud v2 chat's own option (cloudV2Moves.ts `CLOUD_V2_OPTION`: a move, the GitHub card, a pick of the
  /// start), sent to the chat acted on: the bridge's whole answer, whose `_meta` says where things stand.
  /// `to.ticket`: the press reserved for this exact pick (`transport.gesture`), for a set that follows a chat's
  /// start (a move's bridge chat); `to.sessionId`: that chat, when it is not the one acted on yet.
  async setCloudV2Option(
    configId: string,
    value: string,
    to?: { ticket?: string | undefined; sessionId?: string | undefined },
  ): Promise<unknown> {
    const sessionId = to?.sessionId ?? this.actingSessionId;
    if (!sessionId) return undefined;
    return this.request("session/set_config_option", { sessionId, configId, value, ...gestureMeta(to?.ticket) });
  }
  /// The bridge's latest word of the drawn Cloud v2 chat (its machine, terminal and browser), read from the chat's
  /// journal: a chat opened from the list, or in a second pane, heard none of the bridge's live updates, and its
  /// Terminal and Browser said "not connected" for a machine that was up. Kept on the summary; needs no gesture.
  async cloudV2Recall(): Promise<CloudV2Meta | undefined> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return undefined;
    const page = await this.typed("_acpmux/events", {
      sessionId,
      beforeSeq: Number.MAX_SAFE_INTEGER,
      limit: 8,
      kinds: [SESSION_INFO_KIND],
    });
    let latest: CloudV2Meta | undefined;
    let at = -1;
    for (const event of records(page?.events)) {
      const meta = cloudV2Meta(sessionUpdate(event)?._meta);
      const seq = typeof event.seq === "number" ? event.seq : 0;
      if (meta && seq >= at) {
        latest = meta;
        at = seq;
      }
    }
    if (latest && this.summary && this.actingSessionId === sessionId) {
      // The bridge says its whole word each time (bridge.ts `meta`; a cleared start stage is null, so absent here):
      // the latest replaces the kept one, as a live update does, else a start's stage outlived it and read Waking.
      this.summary = { ...this.summary, cloudV2: latest };
      this.emit();
    }
    return latest;
  }
  /// The bridge's latest word of a move of the drawn Cloud v2 chat (cloudV2Moves.ts `moveEnd`), read from the
  /// chat's journal: the bridge says a move's start and end to the chat unasked, and asking for them
  /// (`cloud_move status`) needs a press the person never made. Needs no gesture.
  async cloudV2MoveRecall(): Promise<CloudV2MoveMeta | undefined> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return undefined;
    const page = await this.typed("_acpmux/events", {
      sessionId,
      beforeSeq: Number.MAX_SAFE_INTEGER,
      limit: 16,
      kinds: [SESSION_INFO_KIND],
    });
    let latest: CloudV2MoveMeta | undefined;
    let at = -1;
    for (const event of records(page?.events)) {
      const meta = cloudV2MoveMeta({ _meta: sessionUpdate(event)?._meta });
      const seq = typeof event.seq === "number" ? event.seq : 0;
      if (meta?.move && seq >= at) {
        latest = meta;
        at = seq;
      }
    }
    return latest;
  }
  /// What Cloud v2's bridge tells a chat in no folder unasked (cloudV2GitHub.ts: the repository picker): a session
  /// of `harness` nobody sees is started, each `_meta` of its `session_info_update`s goes to `heard` until it
  /// answers true or `waitMs` is over, and the session is ended. Read from the journal: needs no gesture.
  async cloudV2Told(harness: string, heard: (meta: unknown) => boolean, waitMs = 12_000): Promise<void> {
    const made = await this.request("session/new", newSessionParams({}, harness, true));
    const sessionId = typeof made?.sessionId === "string" ? made.sessionId : undefined;
    // l10n-allow: never shown.
    if (!sessionId) throw new Error("no session");
    try {
      for (const end = Date.now() + waitMs; Date.now() < end && !this.closed;) {
        const page = await this.typed("_acpmux/events", {
          sessionId,
          beforeSeq: Number.MAX_SAFE_INTEGER,
          limit: 4,
          kinds: [SESSION_INFO_KIND],
        });
        if (records(page?.events).some((event) => heard(sessionUpdate(event)?._meta))) return;
        await new Promise((resolve) => setTimeout(resolve, 250));
      }
    } finally {
      this.discard(sessionId);
    }
  }
  /// Whether Cloud let chat `sessionId`'s start in (cloudV2.ts `cloudV2Admission`): the bridge says so on the chat
  /// as soon as it asked Cloud's plan gates, before anything else of the start. The refusal, or undefined once it
  /// is let in, the chat has gone, or `waitMs` is over (the chat then says what happened, as before). Read from
  /// the journal: needs no gesture.
  async cloudV2Admitted(sessionId: string, waitMs = 8000): Promise<CloudV2Refusal | undefined> {
    for (const end = Date.now() + waitMs; Date.now() < end && !this.closed;) {
      const page = await this.typed("_acpmux/events", {
        sessionId,
        beforeSeq: Number.MAX_SAFE_INTEGER,
        limit: 8,
        kinds: [SESSION_INFO_KIND],
      }).catch(() => null);
      if (page === null) return undefined;
      // Newest first: a refusal stands until the chat's next prompt, so the latest word is the answer.
      const said = records(page?.events)
        .map((event) => ({ seq: Number(event.seq) || 0, meta: cloudV2Meta(sessionUpdate(event)?._meta) }))
        .sort((left, right) => right.seq - left.seq)
        .map((entry) => cloudV2Admission(entry.meta))
        .find((entry) => entry !== undefined);
      if (said === true) return undefined;
      if (said) return said;
      await new Promise((resolve) => setTimeout(resolve, 120));
    }
    return undefined;
  }
  /// Asks Cloud v2's bridge with no chat on screen (cloudV2GitHub.ts: the repository picker): a session of
  /// `harness` nobody sees, the one option, the bridge's whole answer, and the session ended. The ticket is taken
  /// first: the session's start would spend the press it rides on.
  /// `keepMs`: the session outlives the answer by that long. The bridge answers `cloud_prewarm` at once and asks
  /// the backend afterwards; a session ended with the answer took the bridge's process with it before it had asked.
  /// `pressed`: a ticket already taken at the person's press (the consent sheet's Agree, inferenceConsent.ts), used
  /// in place of one taken here.
  async cloudV2Ask(harness: string, configId: string, value: string, keepMs = 0, pressed?: string): Promise<unknown> {
    const ticket =
      pressed ??
      (await postNative<{ ticket?: string }>("transport.gesture", {
        intent: { method: "session/set_config_option", params: { configId, value } },
      }).then(
        (reply) => reply?.ticket,
        () => undefined,
      ));
    const made = await this.request("session/new", newSessionParams({}, harness, true));
    const sessionId = typeof made?.sessionId === "string" ? made.sessionId : undefined;
    // l10n-allow: never shown.
    if (!sessionId) throw new Error("no session");
    try {
      return await this.request("session/set_config_option", { sessionId, configId, value, ...gestureMeta(ticket) });
    } finally {
      if (keepMs > 0) setTimeout(() => this.discard(sessionId), keepMs);
      else this.discard(sessionId);
    }
  }
  /// A hint to Cloud v2's bridge from chat `sessionId` itself (cloudV2TypeWake.ts: `cloud_wake`): the one option,
  /// its answer dropped. The chat's summary is not touched, so nothing on screen changes for it.
  async cloudV2Hint(sessionId: string, configId: string, value: string): Promise<void> {
    const ticket = await postNative<{ ticket?: string }>("transport.gesture", {
      intent: { method: "session/set_config_option", params: { configId, value } },
    }).then(
      (reply) => reply?.ticket,
      () => undefined,
    );
    await this.request("session/set_config_option", { sessionId, configId, value, ...gestureMeta(ticket) });
  }
  /// Sets chat `sessionId`'s own icon in acpmux (`_acpmux/rename` `newIcon`: an agent mark id, an emoji, an SF
  /// Symbol), which every surface draws in place of its harness mark. A Cloud v2 chat takes its agent's mark
  /// (cloudV2.ts `cloudV2Icon`).
  async setSessionIcon(sessionId: string, icon: string): Promise<void> {
    await this.request("_acpmux/rename", { sessionId, newIcon: icon });
  }
  /// The session's summary reads the agent's answer and full option list: acpmux sends no session
  /// change for it, so otherwise the chip and menu keep the old level.
  async setConfig(configId: string, value: string, ticket?: string): Promise<void> {
    const sessionId = this.actingSessionId;
    if (!sessionId) return;
    const generation = this.selectionGeneration;
    const result = await this.request("session/set_config_option", {
      sessionId,
      configId,
      value,
      ...gestureMeta(ticket),
    });
    // `summary` is the selected chat's: during a hold it is already the next chat, not the one acted on.
    if (generation !== this.selectionGeneration || sessionId !== this.selectedSessionId) return;
    if (!Array.isArray(result?.configOptions)) return;
    this.summary = { ...this.summary, configOptions: result.configOptions, pendingEffort: undefined };
    this.emit();
  }
  /** The harness and model catalog: server state cached with TanStack Query (catalog.ts), so connect doesn't wait.
   *  With `cwd` (the chat's folder) it also holds that folder's harness profiles (`folder` entries,
   *  docs/add-your-harness.md). A refused `cwd` (older acpmux, folder outside the roots)
   *  falls back to the list without it, so the catalog never empties. */
  async harnesses(cwd?: string): Promise<AcpmuxSnapshot["catalog"]> {
    // The harness list has no models; acpmux serves probed ones apart (modelCatalog.ts). Only this
    // machine's: mergeModelCatalog drops peer rows, and asking peers waited up to their 10 s budget
    // (Leo 2026-11-08: "this shouldn't be so slow
    // to load in"). An acpmux without `localOnly` ignores it.
    const [names, probed] = await Promise.all([
      cwd
        ? this.request("_acpmux/harnesses", { cwd }).catch(() => this.request("_acpmux/harnesses", {}))
        : this.request("_acpmux/harnesses", {}),
      this.request("_acpmux/models", { localOnly: true }).catch(() => undefined),
    ]);
    const catalog = mergeModelCatalog(names, probed);
    const profiles = normalizeFolderProfiles(names);
    if (profiles.length === 0) return catalog;
    // A probed folder profile keeps its models; listed once, as the folder's.
    const ids = new Set(profiles.map((profile) => profile.id));
    const models = new Map(catalog.map((entry) => [entry.id, entry.models]));
    return [
      ...catalog.filter((entry) => !ids.has(entry.id)),
      ...profiles.map((profile) => ({
        ...profile,
        models: models.get(profile.id) ?? profile.models,
      })),
    ];
  }
  /// The perf watch (`_acpmux/perf`, perf_watch.rs): the Inspector's Perf tab enables and reads it;
  /// perfReporter.ts reports the page's timings. A `read` with `waitMs` waits for the next event
  /// (max 30 s).
  perf(params: Record<string, unknown>): Promise<unknown> {
    return this.request("_acpmux/perf", params);
  }
  /// The daemon socket a second reader may dial: the native transcript's Worker
  /// (nativeTranscript/NativeTranscript.tsx), reading off the main thread. Only a real socket has
  /// one; over the bridge the host owns it, and a browser device signs its own.
  nativeLink(): { endpoint: string; protocols?: string[] } | undefined {
    const { endpoint, token, transport, browserDevice } = this.host;
    if (transport !== "acpmux-websocket" || !endpoint || browserDevice) return undefined;
    return { endpoint, protocols: token ? tokenProtocols(token) : undefined };
  }
  /// Another machine's agents: acpmux forwards `_acpmux/harnesses` to the peer in
  /// `_meta.acpmux.peer` (requests.rs, 5 s limit) and answers with its reply plus `peer`. The composer
  /// checks the agent a new chat there will use (machineHarnesses.ts); refusal or timeout rejects,
  /// which holds nothing.
  peerHarnesses(peer: string): Promise<unknown> {
    return this.request("_acpmux/harnesses", { _meta: { acpmux: { peer } } });
  }
  cloudPeerRegistry(peer: string): string | undefined {
    return Object.hasOwn(this.peerCloudRegistries, peer) ? this.peerCloudRegistries[peer] : undefined;
  }
  /// Re-reads acpmux's peers (`_acpmux/status`) as the environment picker opens, so connects and
  /// drops show as they are now. Peer events keep the closed control current when the daemon
  /// advertises them; older daemons keep their last snapshot.
  async refreshPeers(): Promise<void> {
    const since = this.peerEvents.statusStarted();
    const status = await this.request("_acpmux/status", {}).catch(() => undefined);
    if (status === undefined) return;
    this.readPeers(status, since);
    // A held snapshot (chat switching or reattaching) draws peers on release; emitting now would
    // record "connected" before setup says so.
    if (!this.snapshotHold) this.emit();
  }
  private async refreshPeerStates(): Promise<boolean> {
    const read = this.peerEvents.readStarted();
    if (!this.peerEvents.snapshot(await this.request("_acpmux/peers", {}), read)) return false;
    this.applyPeerStates();
    return true;
  }
  /// Reads the peer snapshot off the caller's path and draws it on landing; a held snapshot or
  /// opening connection draws with its own emit.
  private async refreshPeerStatesAndEmit(): Promise<void> {
    const applied = await this.refreshPeerStates().catch(() => false);
    if (applied && !this.closed && !this.opening && !this.snapshotHold) this.emit();
  }
  private applyPeerStates(): void {
    if (this.peerEvents.authoritative) this.defaultMachine = this.peerEvents.defaultMachine;
    const peers = [...this.peerEvents.entries()];
    // A peer the status read lists but an authoritative snapshot omits is not connected; with no
    // entry the picker would read it as ready.
    const unlisted = this.peerEvents.authoritative
      ? Object.fromEntries(this.peers.map((peer) => [peer, false] as const))
      : this.peerConnected;
    this.peerStates = {
      ...(this.peerEvents.authoritative ? {} : this.peerStates),
      ...Object.fromEntries(peers.map(([peer, link]) => [peer, link.state])),
    };
    const links = Object.fromEntries(
      peers.flatMap(([peer, link]) => (link.detail ? [[peer, link.detail] as const] : [])),
    );
    // A note from an older daemon (no detail) leaves no stale whole state.
    const said = new Set(peers.map(([peer]) => peer));
    this.peerLinks = {
      ...Object.fromEntries(
        Object.entries(this.peerEvents.authoritative ? {} : this.peerLinks).filter(([peer]) => !said.has(peer)),
      ),
      ...links,
    };
    this.peerConnected = {
      ...unlisted,
      ...Object.fromEntries(peers.map(([peer, link]) => [peer, link.connected])),
    };
    this.peerStatus = {
      ...(this.peerEvents.authoritative
        ? Object.fromEntries(
            this.peers.map((peer) => {
              // Keeps the last status read (`lastSeen`, `attempts`) for the offline banner.
              const { state: _state, ...seen } = this.peerStatus[peer] ?? {};
              return [peer, { ...seen, connected: false }];
            }),
          )
        : this.peerStatus),
      ...Object.fromEntries(peers.map(([peer, link]) => [peer, { ...this.peerStatus[peer], ...link }])),
    };
    const peer = this.sessions.find((session) => session.sessionId === this.selectedSessionId)?.peer;
    if (typeof peer === "string" && this.peerConnected[peer] === true) this.retryOwedLagRead();
  }
  /// `since`: the status read's tick (`PeerStateEvents.statusStarted`); omitted for a reply that is
  /// not a fresh read of every peer, which then never replaces an event entry.
  private readPeers(status: any, since?: number): void {
    // Asked before a status read that already landed: it would restore what that one replaced.
    if (since !== undefined && !this.peerEvents.statusRead(since, status)) return;
    if (since !== undefined) this.defaultMachine = this.peerEvents.defaultMachine;
    this.peers = Array.isArray(status?.peers)
      ? status.peers
          .map((peer: any) => (typeof peer?.name === "string" ? peer.name : undefined))
          .filter((peer: string | undefined): peer is string => Boolean(peer))
      : [];
    this.peerKinds = peerKindsFromStatus(status);
    noteDeviceKinds(status);
    this.peerCloudRegistries = peerCloudRegistriesFromStatus(status);
    this.peerConnected = peerConnectedFromStatus(status);
    this.peerAgentLogin = peerAgentLoginFromStatus(status);
    this.peerStates = peerStatesFromStatus(status);
    this.peerLinks = peerLinksFromStatus(status);
    this.peerResources = peerResourcesFromStatus(status);
    this.peerGroups = peerGroupsFromStatus(status);
    this.peerStatus = peerStatusFromStatus(status);
    if (this.peerEvents.observed) this.applyPeerStates();
  }
  /// Re-probes every agent's live model list (`_acpmux/models {refresh: true}`): acpmux drops its
  /// lists and asks each harness first (the picker's Refresh models).
  refreshModels(): Promise<unknown> {
    return this.request("_acpmux/models", { refresh: true });
  }
  /// The model catalog acpmux uses (`catalog.get`: fetched, stored or bundled copy plus the public
  /// feed's newer models); `refresh` fetches both first (`catalog.refresh`).
  async modelCatalog(refresh = false): Promise<unknown> {
    if (refresh) await this.request("catalog.refresh", {});
    return this.request("catalog.get", {});
  }
  /// Enables a folder profile (`_acpmux/harness_enable {folder, id}`). Call it straight from the
  /// click or key handler, with no await before: the host takes the gesture, shows its own
  /// confirmation and adds the file's hash (the pane sends none). Cancel rejects with code
  /// `transport.harness_not_confirmed`; if acpmux refused the prompt (no Trust answer, invalid
  /// file) the rejection carries `detail`; if it gave none (down, slow), `reason` is
  /// `harness.prompt_unavailable`.
  harnessEnable(folder: string, id: string): Promise<unknown> {
    return this.request("_acpmux/harness_enable", { folder, id });
  }
  /// The chat's prompts older than its open page, from acpmux's prompt index (`_acpmux/events`
  /// `promptIndex`, `hub/paging.rs` `prompt_index`): pages arrive newest-first but are oldest-first
  /// within, so older pages prepend until `hasMore` ends. The daemon bounds pages by `limit` and
  /// `maxBytes` (one older daemon returned the whole index with `hasMore: false`); one without the
  /// index reads the bounded `user_message` page the request also names.
  private promptIndex?: PromptIndexRead;
  /// `shownEarlierPrompts`' last answer, keyed by its inputs.
  private earlierShown?: {
    heads: PromptHeads;
    before: number;
    list: PromptHeads;
    shed: number;
    held: number;
    withdrawn: number;
  };

  /// Oldest held seq with older history remaining (v1 events; v2 `chatRows` awaits v2 turn-head paging).
  private promptHistoryBefore(sessionId: string): number | undefined {
    if (this.chatRows.view(sessionId)) return undefined;
    if (!this.seqHistoryLeft() || !this.firstSeq) return undefined;
    return this.firstSeq;
  }

  /// The indexed prompts older than every held row (the snapshot's `earlierPrompts`). The first ask
  /// for a chat with older history starts the index's one read once the socket is open.
  private shownEarlierPrompts(): PromptHeads {
    const sessionId = this.selectedSessionId;
    const oldestSeq = sessionId ? this.promptHistoryBefore(sessionId) : undefined;
    if (!sessionId || !oldestSeq) return NO_EARLIER_PROMPTS;
    const before = Math.min(oldestSeq, this.turnOpener?.seq ?? Infinity);
    const index = this.promptIndex;
    const current = index && index.sessionId === sessionId && index.generation === this.selectionGeneration;
    const connected = this.socket?.readyState === WebSocket.OPEN;
    // Wait until the socket is open so a pre-connect kept tail does not poison `promptIndex` with
    // `failed: true`. A failed read retries past its back-off; if backfill/loadOlder overtook the
    // initial 1-page index cursor, fetch the remaining prompt-index pages so earlier prompts appear.
    if (connected) {
      if (!current) void this.readPromptIndex(sessionId, oldestSeq);
      else if (index.failed && index.tries < PROMPT_INDEX_TRIES && Date.now() >= index.retryAt)
        void this.readPromptIndex(sessionId, oldestSeq, index.tries);
      else if (
        !index.failed &&
        !index.read &&
        index.olderCursor !== undefined &&
        before <= index.olderCursor &&
        index.tries < PROMPT_INDEX_TRIES &&
        Date.now() >= index.retryAt
      )
        void this.readPromptIndexNext(index);
    }
    // Until the index names them, prompts a shed let go (`shedOlderHeld`, `shedWindowTop`) are the
    // earlier ones known; the rest stay count-only (`promptCountAwaited`).
    const heads = (current && !index.failed && index.heads) || NO_EARLIER_PROMPTS;
    if (heads === NO_EARLIER_PROMPTS && this.shedPrompts.length === 0) return NO_EARLIER_PROMPTS;
    const indexSteers = current && !index.failed ? index.steerByPromptId : undefined;
    const hasSteers = (indexSteers?.size ?? 0) > 0 || this.shedSteerByPromptId.size > 0;
    const heldVersion = hasSteers ? this.rows.heldPromptIdsVersion : 0;
    const withdrawnVersion = hasSteers ? this.withdrawnSteerVersion : 0;
    const kept = this.earlierShown;
    if (
      kept &&
      kept.heads === heads &&
      kept.before === before &&
      kept.shed === this.shedPromptsVersion &&
      kept.held === heldVersion &&
      kept.withdrawn === withdrawnVersion
    )
      return kept.list;
    const heldPromptIds = this.rows.heldUserPromptIds();
    // Omit any steer in `heads` whose promptId is already held (carried opener across the page cut),
    // withdrawn by a held `steer_withdrawn`, or superseded by a newer shed head in `shedPrompts`.
    let baseHeads = PromptHeads.before(heads, before);
    if (indexSteers?.size && baseHeads.length > 0) {
      const omitSeqs = new Set<number>();
      for (const [pid, seq] of indexSteers) {
        if (seq >= before) continue;
        if (heldPromptIds.has(pid) || this.withdrawnSteerIds.has(pid)) {
          omitSeqs.add(seq);
          continue;
        }
        if (this.shedPrompts.length > 0) {
          const shedAt = PromptHeads.indexOfPromptId(this.shedPrompts, pid);
          if (shedAt >= 0) {
            const shedSeq = PromptHeads.seq(this.shedPrompts, shedAt);
            if (shedSeq < before && shedSeq !== seq) omitSeqs.add(seq);
          }
        }
      }
      if (omitSeqs.size > 0) baseHeads = omitPromptSeqs(baseHeads, omitSeqs);
    }
    let list: PromptHeads;
    if (this.shedPrompts.length === 0) {
      list = baseHeads;
    } else {
      let shedBase = PromptHeads.before(this.shedPrompts, before);
      if (this.shedSteerByPromptId.size > 0 && shedBase.length > 0) {
        const omitShedSeqs = new Set<number>();
        for (const [pid, seq] of this.shedSteerByPromptId) {
          if (seq < before && (heldPromptIds.has(pid) || this.withdrawnSteerIds.has(pid))) omitShedSeqs.add(seq);
        }
        if (omitShedSeqs.size > 0) shedBase = omitPromptSeqs(shedBase, omitShedSeqs);
      }
      if (baseHeads.length === 0) {
        list = shedBase;
      } else {
        const shedSteers = new Set<string>(this.shedSteerByPromptId.keys());
        list = mergeWithoutDuplicateSteers(baseHeads, PromptHeads.heads(shedBase), shedSteers, -Infinity, before);
      }
    }
    this.earlierShown = {
      heads,
      before,
      list,
      shed: this.shedPromptsVersion,
      held: heldVersion,
      withdrawn: withdrawnVersion,
    };
    return list;
  }

  /// Whether `canLoadOlder` holds only pre-turn metadata (e.g. `available_commands_update` > 16 KB),
  /// with zero older user turns left: brand-new (`turnCount <= 0`), all turns already loaded (v1 or
  /// store), or `promptIndex` finished cleanly with none.
  private hasNoOlderTurns(canLoadOlder: boolean, shownRows: readonly AcpmuxRow[], earlierCount: number): boolean {
    if (!canLoadOlder || earlierCount > 0 || this.nativeBefore() !== undefined) return false;
    const sessionId = this.selectedSessionId;
    if (!sessionId) return false;
    const index = this.promptIndex;
    if (
      index?.heads &&
      !index.failed &&
      index.olderCursor === undefined &&
      index.sessionId === sessionId &&
      index.generation === this.selectionGeneration
    )
      return true;
    const summary = this.summary?.sessionId === sessionId ? this.summary : undefined;
    if (typeof summary?.turnCount !== "number") return false;
    if (summary.turnCount <= 0) return true;
    let loaded = 0;
    for (let i = 0; i < shownRows.length; i += 1) {
      const row = shownRows[i]!;
      if (row.kind === "user" && !row.steer && !row.pending) {
        loaded += 1;
        if (loaded >= summary.turnCount) return true;
      }
    }
    return false;
  }

  /// The chat's prompt count from its summary (`turnCount`) while the rail lacks some prompts:
  /// older history is left and the index has not answered, or the daemon has none. The rail gets
  /// full height on the first frame (snapshot `promptCount`; Leo, 2026-11-01: "i also want the left
  /// scroll rail to be starting off to its max height if there truly are that many prompts in the chat").
  private promptCountAwaited(): number | undefined {
    const sessionId = this.selectedSessionId;
    if (!sessionId || !this.promptHistoryBefore(sessionId)) return undefined;
    const index = this.promptIndex;
    if (
      index?.heads &&
      !index.failed &&
      index.olderCursor === undefined &&
      index.sessionId === sessionId &&
      index.generation === this.selectionGeneration
    )
      return undefined;
    const summary = this.summary?.sessionId === sessionId ? this.summary : undefined;
    const count = Number(summary?.turnCount ?? 0);
    return count > 0 ? count : undefined;
  }

  /// The open chat's reply previews read for turns the prompt index carried none for (RFD 0199 4b).
  private turnPreviewCache?: { sessionId: string; previews: TurnPreviews };

  /// The start of the reply to the prompt at SEQ, for the rail's card on a turn whose reply is not
  /// held and that the index carried no reply head for (an older daemon): one bounded page after SEQ,
  /// kept in a per-chat LRU (direct/turnPreviews.ts). Undefined when it cannot be read.
  loadTurnPreview(seq: number): Promise<string | undefined> {
    const sessionId = this.selectedSessionId;
    if (!sessionId || !Number.isSafeInteger(seq) || seq < 0) return Promise.resolve(undefined);
    let cache = this.turnPreviewCache;
    if (cache?.sessionId !== sessionId) {
      cache = {
        sessionId,
        previews: new TurnPreviews(async (at) => {
          const result = await this.typed("_acpmux/events", turnPreviewParams(sessionId, at));
          return previewFromEvents(result, at) || undefined;
        }),
      };
      this.turnPreviewCache = cache;
    }
    return cache.previews.load(seq);
  }

  /// The rail's ask for the prompt index, from a hover or click on a pending tick (ThreadMinimap
  /// `loadPromptIndex`): resolves true once the index names the chat's earlier prompts, false when
  /// it cannot. One read at a time per chat, answer kept; a failed read retries past its back-off,
  /// so a sweep over a hundred ticks asks at most once.
  loadPromptIndex(): Promise<boolean> {
    const sessionId = this.selectedSessionId;
    const oldestSeq = sessionId ? this.promptHistoryBefore(sessionId) : undefined;
    if (!sessionId || !oldestSeq || this.socket?.readyState !== WebSocket.OPEN) return Promise.resolve(false);
    const index = this.promptIndex;
    if (!index || index.sessionId !== sessionId || index.generation !== this.selectionGeneration)
      return this.readPromptIndex(sessionId, oldestSeq, 0, true);
    if (index.read) return index.read;
    if (!index.failed && index.olderCursor === undefined) return Promise.resolve(index.heads !== undefined);
    if (Date.now() < index.retryAt) return Promise.resolve(false);
    if (!index.failed && index.olderCursor !== undefined) return this.readPromptIndexRest(index);
    return this.readPromptIndex(sessionId, oldestSeq, index.tries, true);
  }

  /// The open's read of the prompt index: uses `includeReplies: false` so Rust skips the 4 MiB
  /// raw-log reply scan and streams the full prompt skeleton from `kind_index` in ~1 round trip,
  /// eliminating unloaded `pending` prompt chunks in long trajectories. Hover reply previews still
  /// load on demand via `loadTurnPreview`.
  private readPromptIndex(sessionId: string, before: number, tries = 0, whole = false): Promise<boolean> {
    const generation = this.selectionGeneration;
    this.promptIndex?.cancel?.();
    const entry: PromptIndexRead = { sessionId, generation, tries: tries + 1, retryAt: 0, pages: [] };
    this.promptIndex = entry;
    const { read, settle } = settler();
    entry.read = read;
    // The first snapshot needs only the bounded tail; promptCount (summary `turnCount`) keeps the
    // rail's final geometry while prompt-index pages arrive. Even a local daemon's instant reply
    // must not precede that paint.
    const cancelPaint = afterPaint(() => {
      entry.cancel = undefined;
      if (this.closed || this.promptIndex !== entry || generation !== this.selectionGeneration) {
        settle(false);
        return;
      }
      this.readPromptIndexPages(entry, before, whole, settle);
    });
    entry.cancel = () => {
      cancelPaint();
      settle(false);
    };
    return read;
  }

  /// Reads one more prompt-index page past `olderCursor` when history loading overtakes the initial page.
  private readPromptIndexNext(entry: PromptIndexRead): Promise<boolean> {
    const cursor = entry.olderCursor!;
    const { read, settle } = settler();
    entry.read = read;
    entry.cancel = () => settle(false);
    this.readPromptIndexPages(entry, cursor, false, settle);
    return read;
  }

  /// The rail's ask past the open's page: reads every older page from `olderCursor`. A failed read keeps the
  /// pages read and the cursor, and is asked again past its back-off.
  private readPromptIndexRest(entry: PromptIndexRead): Promise<boolean> {
    const cursor = entry.olderCursor!;
    const { read, settle } = settler();
    entry.read = read;
    entry.cancel = () => settle(false);
    this.readPromptIndexPages(entry, cursor, true, settle);
    return read;
  }

  /// Whether the host/daemon refused `includeReplies` on `_acpmux/events` (older relay policy or daemon).
  private promptIndexSupportsNoReplies = true;

  /// Reads prompt-index pages from `cursor` into `entry`: one (`whole` false, `olderCursor` kept when more are
  /// left) or until `hasMore` ends (emitting progressively after the first page so long chats paint at once).
  private readPromptIndexPages(
    entry: PromptIndexRead,
    cursor: number,
    whole: boolean,
    settle: (value: boolean) => void,
  ): void {
    const pages = (entry.pages ??= []);
    const partial = entry.olderCursor !== undefined;
    let pagesRead = 0;
    const MAX_INDEX_PAGES = 20;
    const readPage = (at: number): void => {
      const request = (omitIncludeReplies: boolean) =>
        this.typed(
          "_acpmux/events",
          {
            sessionId: entry.sessionId,
            beforeSeq: at,
            promptIndex: true,
            ...(omitIncludeReplies ? {} : { includeReplies: false }),
            kinds: ["user_message"],
            limit: 5000,
            maxBytes: PROMPT_INDEX_BYTES,
          },
          PROMPT_INDEX_DEADLINE_MS,
        );
      void request(!this.promptIndexSupportsNoReplies)
        .catch((error: any) => {
          if (
            this.promptIndexSupportsNoReplies &&
            (error?.code === "transport.intent_invalid" ||
              error?.code === -32602 ||
              /includeReplies/i.test(String(error?.message ?? "")))
          ) {
            this.promptIndexSupportsNoReplies = false;
            return request(true);
          }
          throw error;
        })
        .then((result: any) => {
          if (this.closed || this.promptIndex !== entry) {
            settle(false);
            return;
          }
          pagesRead += 1;
          const pageEvents = records(result?.events);
          const page: InternalPromptHead[] = [];
          const incomingContext = this.incomingContext();
          for (const event of pageEvents) {
            if (event.dir !== "mux" || event.kind !== "user_message") continue;
            if (!startsTurn(event) && !isPersonSteerEvent(event, { raw: false, context: incomingContext })) continue;
            const promptId = typeof event.msg?.promptId === "string" ? event.msg.promptId : undefined;
            page.push({
              seq: event.seq,
              at: event.at,
              text: String(event.msg?.text ?? "").slice(0, 240),
              ...(promptId ? { promptId } : {}),
              ...(event.msg?.steer === true ? { steer: true as const } : {}),
              // Untyped: paging.rs `prompt_index_msg`
              ...(event.msg?.others === true ? { others: true as const } : {}),
              // Reply head (`prompt_index`, RFD 0199 §1).
              ...(typeof event.msg?.reply === "string" && event.msg.reply
                ? { reply: event.msg.reply.slice(0, REPLY_HEAD_CHARS) }
                : {}),
            });
          }
          if (page.length > 0) pages.push(page);
          // Oldest-first pages: the cursor is the first raw event (maybe an omitted non-person
          // steer), so prompt rows may have gaps.
          const next = pageEvents[0]?.seq;
          const more = result?.hasMore === true && next !== undefined && next < at;
          if (more && whole && pagesRead < MAX_INDEX_PAGES) {
            readPage(next);
            return;
          }
          const combined = pages.length === 1 ? pages[0]! : [...pages].reverse().flat();
          const deduped = dedupPromptHeadsByPromptId(combined);
          const steerByPromptId = new Map<string, number>();
          for (const head of deduped) if (head.steer && head.promptId) steerByPromptId.set(head.promptId, head.seq);
          entry.heads = PromptHeads.of(deduped);
          entry.steerByPromptId = steerByPromptId.size > 0 ? steerByPromptId : undefined;
          entry.olderCursor = more ? next : undefined;
          entry.read = undefined;
          entry.cancel = undefined;
          this.emit();
          settle(!more);
        })
        .catch(() => {
          if (this.promptIndex !== entry) {
            settle(false);
            return;
          }
          entry.read = undefined;
          entry.cancel = undefined;
          const retryDelay = Math.min(PROMPT_INDEX_RETRY_CAP_MS, PROMPT_INDEX_RETRY_MS * entry.tries);
          entry.retryAt = Date.now() + retryDelay;
          // Past the open's page, the pages read stay shown and the rail asks for the rest again.
          if (partial || pages.length > 0) {
            entry.tries += 1;
            settle(false);
            return;
          }
          // No index: keep promptCountAwaited while paging; schedule a retry on idle chats too.
          entry.heads = PromptHeads.EMPTY;
          entry.pages = [];
          entry.failed = true;
          if (entry.tries < PROMPT_INDEX_TRIES && !this.closed) {
            const retryTimer = setTimeout(() => {
              if (this.closed || this.promptIndex !== entry || this.selectionGeneration !== entry.generation) return;
              if (this.socket?.readyState === WebSocket.OPEN) this.emit();
            }, retryDelay);
            entry.cancel = () => clearTimeout(retryTimer);
          }
          settle(false);
        });
    };
    readPage(cursor);
  }

  /// Seeks an indexed prompt's page in one read (`_acpmux/events` takes both cursors);
  /// `fetchOlder` walks from the held tail.
  private indexedPage(seq: number): Promise<EventRecord[]> | undefined {
    const sessionId = this.selectedSessionId;
    const generation = this.selectionGeneration;
    if (!sessionId || !Number.isFinite(seq) || seq < 1) return undefined;
    const bucket = Math.floor(seq / INDEXED_PAGE_RADIUS);
    const key = `${sessionId}:${generation}:${bucket}`;
    const held = this.indexedPages.get(key);
    if (held) return held;
    const after = Math.max(0, seq - INDEXED_PAGE_RADIUS);
    const before = seq + INDEXED_PAGE_RADIUS + 1;
    const kinds = ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])];
    const read = this.sealedEvents(
      {
        sessionId,
        afterSeq: after,
        beforeSeq: before,
        limit: INDEXED_PAGE_LIMIT,
        maxBytes: OLDER_PAGE_BYTES,
        kinds,
      },
      PROMPT_INDEX_DEADLINE_MS,
    )
      .then((result: any) => {
        if (this.closed || generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return [];
        return records(result?.events);
      })
      .catch(() => []);
    this.indexedPages.set(key, read);
    // Holds the target till neighbors settle, not old drags.
    // ends: each pass deletes the oldest key or breaks
    while (this.indexedPages.size > INDEXED_PAGE_CACHE_LIMIT) {
      const oldest = this.indexedPages.keys().next().value;
      if (oldest === undefined || oldest === key) break;
      this.indexedPages.delete(oldest);
    }
    return read;
  }

  private mergeIndexedPage(read: EventRecord[], target = -Infinity): boolean {
    if (!read.length) return false;
    const before = this.events.length ? this.events[0]!.seq : Number.POSITIVE_INFINITY;
    const pageStart = Math.min(...read.map((event) => event.seq));
    const tailStart = this.firstSeq ?? Number.POSITIVE_INFINITY;
    const page = wholeTurnsAboveHole(read, target, tailStart);
    // A page wholly above the held records (which start a turn) folds alone (`foldOlder`);
    // refolding the held window per click cost 130 ms `reduceEvent` at n=500 (bench/chat-fast-scroll.bench.ts).
    const alone = this.olderIndexedRecords(page, tailStart);
    if (alone && alone.head > 0) {
      // Held start mid-turn (common on open): `dropHeldRun` the head; it refolds with the page.
      this.dropHeldRun(0, alone.head);
    }
    this.events = mergeEventRecords(this.events, alone ? alone.older : page);
    this.sawPrompts(page);
    if (alone) this.foldOlder(alone.older);
    // Preserve the live queue/permissions and the reconnect reader anchor while replaying the
    // newly held records, as `checkFinishedTurn` does for a narrow repair read.
    else this.rebuildKeepingLiveState(Math.min(before, ...page.map((event) => event.seq)) - 1);
    const held = new Set(this.events.map((event) => event.seq));
    for (const row of indexedPromptPlaceholders(
      this.promptIndex?.heads ?? PromptHeads.EMPTY,
      held,
      pageStart,
      tailStart,
    ))
      this.indexedPlaceholders.set(row.id, row);
    this.emit("history");
    // Hole below the page: older reads start at `firstSeq`, so read it forward in background.
    const pageEnd = Math.max(...page.map((event) => event.seq));
    if (Number.isFinite(tailStart) && pageEnd + 1 < tailStart) {
      this.indexedGaps.unshift({ after: pageEnd, before: tailStart });
      this.startIndexedGapFill();
    }
    return true;
  }

  /// Whether folding `page` alone can interact with an active compaction fence or retired compaction
  /// turn (`compactionFenceSeq` / `retiredCompactionTurnId`), requiring a chronological rebuild.
  /// Pages wholly before the fence/retired turn (and not part of a cut held turn that holds it) are
  /// safe to fold incrementally with `foldOlder`.
  private touchesCompactionFence(page: readonly EventRecord[], heldEvents: readonly EventRecord[]): boolean {
    if (this.compactionFenceSeq === undefined && this.retiredCompactionTurnId === undefined) return false;
    let pageMaxSeq = -Infinity;
    for (const event of page) {
      if (event.seq > pageMaxSeq) pageMaxSeq = event.seq;
      if (this.retiredCompactionTurnId !== undefined && event.msg?.turnId === this.retiredCompactionTurnId) return true;
    }
    const firstHeld = heldEvents[0];
    const cutHeldTurn = firstHeld !== undefined && !startsTurn(firstHeld);
    const firstHeldTurnSeq = cutHeldTurn ? heldEvents.find(startsTurn)?.seq : undefined;
    if (this.compactionFenceSeq !== undefined) {
      if (pageMaxSeq >= this.compactionFenceSeq) return true;
      // Held events start mid-turn right before the fenced prompt: an inner page of that cut turn
      // may still bring records from the retired turn, so replay chronologically.
      if (cutHeldTurn && (firstHeldTurnSeq === undefined || this.compactionFenceSeq <= firstHeldTurnSeq)) return true;
    }
    if (this.retiredCompactionTurnId !== undefined) {
      const retiredAt = this.retiredCompactionSeq ?? this.rows.get(`summary-${this.retiredCompactionTurnId}`)?.seq;
      if (retiredAt === undefined || pageMaxSeq >= retiredAt) return true;
      // Held events start mid-turn inside the retired turn: an inner page may lack `turnId` on
      // session updates, so replay chronologically.
      if (cutHeldTurn && (firstHeldTurnSeq === undefined || retiredAt < firstHeldTurnSeq)) return true;
    }
    return false;
  }

  /// Indexed `page` records that fold alone (`foldOlder`), oldest first, with `head`: held records
  /// before the first turn start, dropped first. Undefined: refold whole (`mergeIndexedPage`). Safe
  /// if no row spans both sides, no Stop or compaction fence moves a held prompt, and no opener
  /// or shed split stands in for page records.
  private olderIndexedRecords(
    page: readonly EventRecord[],
    tailStart: number,
  ): { older: EventRecord[]; head: number } | undefined {
    if (!Number.isFinite(tailStart) || this.events.length === 0) return undefined;
    if (this.turnOpener || this.splits.size > 0) return undefined;
    // `head` (held before the first turn start) refolds with the page unless a row spans it (`spanCut`).
    let head = 0;
    if (!startsTurn(this.events[0]!)) {
      head = this.events.findIndex(startsTurn);
      if (head <= 0) return undefined;
      const unspanned = spanCut(this.events, head, (seq) => {
        let from = this.rows.spanningFrom(seq);
        for (const [id, first] of this.subagentFirstSeen)
          if (first < seq && (this.subagentLastSeen.get(id) ?? -Infinity) >= seq) from = Math.min(from, first);
        return from;
      });
      if (unspanned !== head) return undefined;
    }
    const older: EventRecord[] = this.events.slice(0, head);
    for (const event of page) {
      if (event.seq < tailStart) older.push(event);
      // A page record among the held ones that they do not hold changes their rows: refold them.
      else if (!holdsSeq(this.events, event.seq)) return undefined;
    }
    if (older.length === head) return undefined;
    older.sort((a, b) => a.seq - b.seq);
    if (this.touchesCompactionFence(older, head > 0 ? this.events.slice(head) : this.events)) return undefined;
    const crossesStop = older.some(
      (event) =>
        event.dir === "mux" &&
        event.kind === "turn_result" &&
        event.msg?.cancelForced === true &&
        typeof event.msg?.turnId === "string",
    );
    if (crossesStop) return undefined;
    // Page's last turn must end (`endsTurnBefore`): an open one (streaming reply, or typing row
    // above a hole) needs a whole refold (`wholeTurnsAboveHole`).
    if (!endsTurnBefore([...older, this.events[head]!], older.length)) return undefined;
    return { older, head };
  }

  private clearIndexedHistory(): void {
    // `?.`: test clients from prototype
    this.indexedPlaceholders?.clear();
    this.indexedPages?.clear();
    this.indexedGaps = [];
  }

  /// Runs `fillIndexedGaps` once at a time; stale restarts, failures retry on LAG_RETRY_MS,
  /// then wait for the next jump.
  private startIndexedGapFill(attempt = 0): void {
    if (this.indexedGapFill || this.closed) return;
    this.indexedGapFill = this.fillIndexedGaps().then((ended) => {
      this.indexedGapFill = undefined;
      if (this.closed || this.indexedGaps.length === 0) return;
      if (ended === "stale") this.startIndexedGapFill();
      else if (ended === "failed") {
        const delay = LAG_RETRY_MS[attempt];
        const generation = this.selectionGeneration;
        if (delay !== undefined)
          setTimeout(() => {
            if (generation === this.selectionGeneration) this.startIndexedGapFill(attempt + 1);
          }, delay);
      }
    });
  }

  /// Fills indexed gaps forward, one OLDER_PAGE_BYTES page at a time (relay max), merging each
  /// on arrival; new jumps first; another chat/visit/held history ends it.
  private async fillIndexedGaps(): Promise<"done" | "stale" | "failed"> {
    const sessionId = this.selectedSessionId;
    const generation = this.selectionGeneration;
    const epoch = this.historyEpoch;
    const stale = () =>
      this.closed ||
      generation !== this.selectionGeneration ||
      this.selectedSessionId !== sessionId ||
      epoch !== this.historyEpoch;
    const kinds = ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])];
    // Undrawn pages: oldest seq, count
    let undrawnFrom = Number.POSITIVE_INFINITY;
    let undrawn = 0;
    let drawn = 0;
    let reads = 0;
    const draw = () => {
      if (undrawn === 0) return;
      this.rebuildKeepingLiveState(undrawnFrom - 1);
      for (const [id, row] of this.indexedPlaceholders)
        if (row.seq !== undefined && this.events[firstHeldFrom(this.events, row.seq)]?.seq === row.seq)
          this.indexedPlaceholders.delete(id);
      this.emit("history");
      undrawnFrom = Number.POSITIVE_INFINITY;
      undrawn = 0;
      drawn += 1;
    };
    if (!sessionId) return "done";
    // ends: each pass drops the front gap or advances its `after`
    while (!stale()) {
      const gap = this.indexedGaps[0];
      if (!gap) {
        draw();
        return "done";
      }
      if (gap.after + 1 >= gap.before) {
        this.indexedGaps.shift();
        continue;
      }
      // A frame per read: ~1 ms local reads ran back to back, delaying the jump's paint 0.5 s
      // (1,300 back of 1,500 turns, bench/chat-fast-scroll.bench.ts; Leo 2026-11-22: "clicking along
      // the scroll rail sometimes delayed/didn't load"). INDEXED_GAP_FIRST_PAINTS: jump draws first.
      for (let paint = 0; paint < (reads === 0 ? INDEXED_GAP_FIRST_PAINTS : 1); paint += 1)
        await new Promise<void>((resolve) => afterPaint(resolve));
      reads += 1;
      if (stale()) return "stale";
      let result: any;
      try {
        // No `beforeSeq`: acpmux would read newest first (server/requests.rs).
        result = await this.typed("_acpmux/events", {
          sessionId,
          afterSeq: gap.after,
          limit: OLDER_PAGE_RECORDS,
          maxBytes: OLDER_PAGE_BYTES,
          kinds,
        });
      } catch {
        if (stale()) return "stale";
        draw();
        return "failed";
      }
      if (stale()) return "stale";
      const read = records(result?.events);
      const page = read.filter((event) => event.seq > gap.after && event.seq < gap.before);
      const reachedTail = result?.hasMore !== true || read.some((event) => event.seq >= gap.before - 1);
      if (page.length === 0) {
        if (this.indexedGaps[0] === gap) this.indexedGaps.shift();
        continue;
      }
      gap.after = reachedTail ? gap.before - 1 : Math.max(...page.map((event) => event.seq));
      this.events = mergeEventRecords(this.events, page);
      this.sawPrompts(page);
      undrawnFrom = Math.min(undrawnFrom, page[0]!.seq);
      undrawn += 1;
      // First page draws now; rest batch.
      if (drawn === 0 || undrawn >= INDEXED_GAP_PAGES_PER_DRAW) draw();
    }
    return "stale";
  }

  /// Pages history in until `seq` is held (a rail tick older than held rows, `earlierPrompts`), via
  /// `loadOlder` steps through `seq`; a no-op step or another chat ends it. True once held.
  async loadThrough(seq: number): Promise<boolean> {
    if (this.newerLeft && seq > this.newerLeft.after) return this.jumpNewer(seq);
    const generation = this.selectionGeneration;
    const sessionId = this.selectedSessionId;
    if (!sessionId || this.chatRows.holds(sessionId)) return false;
    const held = () => generation === this.selectionGeneration && this.firstSeq !== undefined && this.firstSeq <= seq;
    // The prompt index gives the target's seq: far jumps read oldest-first from `seq - 1` (without
    // `beforeSeq`, which walks backward and hits `maxBytes` before reaching `seq` on dense chats),
    // returning ~18-30 whole turns in one round trip; near jumps merge an indexed page; older
    // daemons fall back to the page walker.
    const heads = this.promptIndex?.heads;
    const headAt = heads ? PromptHeads.indexOfSeq(heads, seq) : -1;
    const farWindowable =
      this.firstSeq !== undefined &&
      this.firstSeq - seq > HELD_RECORDS &&
      this.replayThrough === undefined &&
      (this.events[0]?.seq ?? 1) >= 1;
    const indexed =
      headAt >= 0
        ? farWindowable
          ? this.sealedEvents(
              {
                sessionId,
                afterSeq: Math.max(0, seq - 1),
                limit: 300,
                maxBytes: OLDER_PAGE_BYTES,
                kinds: ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])],
              },
              PROMPT_INDEX_DEADLINE_MS,
            )
              .then((result: any) =>
                this.closed || generation !== this.selectionGeneration || this.selectedSessionId !== sessionId
                  ? []
                  : records(result?.events),
              )
              .catch(() => [])
          : this.indexedPage(seq)
        : undefined;
    if (indexed) {
      let page = await indexed;
      if (generation !== this.selectionGeneration || this.selectedSessionId === undefined) return false;
      // `_acpmux/events` returns newest-first backward from `beforeSeq` (`seq + INDEXED_PAGE_RADIUS + 1`).
      // On dense chats or byte-capped mesh hubs, that wide window can fill up before reaching `seq`.
      // Follow up with one tight window capped at the next prompt (or `seq + 60`) so far rail jumps
      // still land in ~1 extra round trip instead of walking every page back from the tail.
      if (!page.some((event) => event.seq === seq) && page.length > 0 && page[0]!.seq > seq) {
        const nextHeadSeq = heads && headAt + 1 < heads.length ? PromptHeads.seq(heads, headAt + 1) : undefined;
        const focusBefore = Math.max(seq + 1, Math.min(page[0]!.seq, nextHeadSeq ?? seq + 60, seq + 60));
        const kinds = ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])];
        const focused = await this.sealedEvents(
          {
            sessionId: this.selectedSessionId,
            afterSeq: Math.max(0, seq - 4),
            beforeSeq: focusBefore,
            limit: INDEXED_PAGE_LIMIT,
            maxBytes: OLDER_PAGE_BYTES,
            kinds,
          },
          PROMPT_INDEX_DEADLINE_MS,
        )
          .then((result: any) =>
            this.closed || generation !== this.selectionGeneration ? [] : records(result?.events),
          )
          .catch(() => []);
        if (generation !== this.selectionGeneration || this.selectedSessionId === undefined) return false;
        if (focused.some((event) => event.seq === seq)) page = focused;
      }
      const targetEvent = page.find((event) => event.seq === seq);
      if (targetEvent) {
        // Far: target page becomes the held window; the gap stays unread (space, rail ticks) till
        // scrolled to, not all read and held. If `seq` is a mid-turn person steer, fetch the turn
        // opener immediately preceding it so `jumpWindow` can start at the turn boundary.
        if (this.jumpWindow(page, seq)) return held();
        if (farWindowable && !startsTurn(targetEvent)) {
          const kinds = ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])];
          const prior = await this.sealedEvents(
            {
              sessionId: this.selectedSessionId,
              beforeSeq: seq,
              limit: OLDER_REST_PAGE_RECORDS,
              maxBytes: OLDER_REST_PAGE_BYTES,
              kinds,
            },
            PROMPT_INDEX_DEADLINE_MS,
          )
            .then((result: any) =>
              this.closed || generation !== this.selectionGeneration ? [] : records(result?.events),
            )
            .catch(() => []);
          if (generation !== this.selectionGeneration || this.selectedSessionId === undefined) return false;
          if (prior.length > 0 && this.jumpWindow([...prior, ...page], seq)) return held();
        }
        this.mergeIndexedPage(page, seq);
        void this.indexedPage(Math.max(1, seq - INDEXED_PAGE_RADIUS));
        void this.indexedPage(seq + INDEXED_PAGE_RADIUS);
        if (held()) return true;
      }
    }
    // Walk until held: each loadOlder publishes one page, so a fixed cap fails far jumps.
    // ends: a step that leaves `firstSeq` where it was returns
    for (;;) {
      const from = this.firstSeq;
      if (held()) return true;
      if (generation !== this.selectionGeneration || from === undefined || !this.seqHistoryLeft()) return false;
      await this.loadOlder(seq);
      if (this.firstSeq === from) return held();
    }
  }

  /// Pages older events in without reattaching; drops pages landing after reselection.
  /// `through`: read until that seq is held (`loadThrough`). `fill`: rows underfill the view; land at
  /// the first older turn start. `rising`: scrolling up (OlderAhead): big page (OLDER_PAGE_BYTES),
  /// read-ahead. `ahead`: VirtualTranscript `checkOlder`, not the reader or `chat.history`.
  loadOlder(through?: number, fill = false, rising = false, ahead = false): Promise<void> {
    // A chat on the store pages from it.
    if (this.selectedSessionId && this.chatRows.holds(this.selectedSessionId))
      return Promise.resolve(void this.chatRows.page(this.selectedSessionId));
    if (!this.canPageOlder()) return Promise.resolve();
    // A following view declines read-ahead of shed records: each page refolded the held window and the
    // next record shed it again (~7/s at 60 chunks, 2,000 lines/s: a third of the main thread). Scrolling
    // up stops following; `through` and `chat.history` still read. A read for a band in sight (not `ahead`:
    // VirtualTranscript `onLoadOlder` `near`, a turn's end) still reads, and holds the next count shed off
    // for `HELD_KEPT` records (`shedRetryAt`), so a running turn sheds and refills at most once a shed's span.
    const shedWhileFollowing = this.following && this.shedFollowingGeneration === this.selectionGeneration;
    if (ahead && shedWhileFollowing) return Promise.resolve();
    // An ask while a page is still landing is for the page after it (the view asked with the rows that
    // page brought): read it once that one settles. Handing back the in-flight read settled this ask
    // with nothing, so the view waited out its recheck (VirtualTranscript.tsx OLDER_RECHECK_MS, 500 ms)
    // and read the next page then: a god chat's read-ahead landed in the 5 s at rest after a switch
    // (bench/chat-switch.bench.ts chat_switch.god.unread.idle_wakeups, 20 wakeups: the recheck, the
    // page's commit and the frame budget's 12 frames).
    const inFlight = this.loadingOlder;
    if (inFlight) {
      const generation = this.selectionGeneration;
      const pagingEpoch = this.olderPagingEpoch;
      const next = () =>
        generation === this.selectionGeneration && this.canPageOlder(pagingEpoch)
          ? this.loadOlder(through, fill, rising, ahead)
          : undefined;
      return inFlight.then(next, next);
    }
    // Inside a failed page's back-off, wait then read: returning at once stranded a top-scrolled
    // 720-turn chat (Leo 2026-10-21).
    const wait = this.olderRetryAt - Date.now();
    const generation = this.selectionGeneration;
    const pagingEpoch = this.olderPagingEpoch;
    const read =
      wait > 0
        ? this.olderDelay
            .wait(wait)
            .then((ready) =>
              ready && this.canPageOlder(pagingEpoch) && generation === this.selectionGeneration
                ? this.fetchOlder(pagingEpoch, through, fill, rising)
                : undefined,
            )
        : this.fetchOlder(pagingEpoch, through, fill, rising);
    const loading = read
      .catch((error: unknown) => {
        if (this.canPageOlder(pagingEpoch) && generation === this.selectionGeneration)
          this.olderRetryAt = Date.now() + 2_000;
        throw error;
      })
      .finally(() => {
        if (this.loadingOlder === loading) this.loadingOlder = undefined;
        // Counted from what the page brought.
        if (shedWhileFollowing && generation === this.selectionGeneration)
          this.shedRetryAt = Math.max(this.shedRetryAt, this.events.length + HELD_KEPT);
      });
    this.loadingOlder = loading;
    return loading;
  }

  /// Reads a fold's children on disclose.
  loadFold(fold: number): Promise<void> {
    if (this.selectedSessionId && this.chatRows.holds(this.selectedSessionId))
      this.chatRows.pageFold(this.selectedSessionId, fold);
    return Promise.resolve();
  }
  /// Read-ahead pages (`readOlderAhead`) by `beforeSeq`, keyed by `olderKey`.
  private olderAhead?: { key: string; pages: Map<number, Promise<any>> };
  /// Records an older page read but didn't land (`fetchOlder` keeps whole turns): `before` = oldest
  /// seq read, `from` = held first seq. The next ask lands them, never rereading.
  private olderCarry?: { key: string; before: number; from: number; events: EventRecord[] };
  /// This chat's carry, if it still meets the held records.
  private olderCarryFor(sessionId: string, pagingEpoch: number) {
    const carry = this.olderCarry;
    return carry?.key === this.olderKey(sessionId, pagingEpoch) && carry.from === this.firstSeq ? carry : undefined;
  }
  private olderKey(sessionId: string, pagingEpoch: number): string {
    return `${sessionId}\u0000${this.selectionGeneration}\u0000${this.historyEpoch}\u0000${pagingEpoch}`;
  }
  /// `_acpmux/events` for an older page: a page read before that cannot change answers from
  /// memory (`sealedPages`), else it is read and kept if it cannot change.
  /// `sent` is what goes to the daemon when it differs from the key (a turn window sends its cursor, not
  /// `beforeSeq`).
  private sealedEvents(
    ask: SealedPageAsk & { kinds: string[] },
    deadline?: number,
    sent: SealedPageAsk & { kinds: string[] } = ask,
  ): Promise<any> {
    const kept = this.sealedPages.get(ask);
    if (kept) return Promise.resolve(kept);
    return this.typed("_acpmux/events", sent, deadline).then((result: any) => {
      this.sealedPages.note(ask, result);
      return result;
    });
  }
  /// Older page before `before`: read-ahead, else a read (`rest`: OLDER_REST_PAGE_BYTES).
  private olderPage(sessionId: string, before: number, pagingEpoch: number, rest = false): Promise<any> {
    const ahead = this.olderAhead;
    const kept = ahead?.key === this.olderKey(sessionId, pagingEpoch) ? ahead.pages.get(before) : undefined;
    if (kept) {
      ahead!.pages.delete(before);
      return kept;
    }
    const caps = {
      limit: rest ? OLDER_REST_PAGE_RECORDS : OLDER_PAGE_RECORDS,
      maxBytes: rest ? OLDER_REST_PAGE_BYTES : OLDER_PAGE_BYTES,
      // "transcript" omits preset approvals (paging.rs); locally they come with the older page
      // that holds them.
      kinds: ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])],
    };
    if (!this.pagesByTurnWindow()) return this.sealedEvents({ sessionId, beforeSeq: before, ...caps });
    // Whole turns before `before` (direct/turnWindow.ts); the reply's cursor chains the next read. A window
    // read before was answered from memory too (`sealedPages`, keyed by its turns and cursor, sealed by
    // `before`), so the revisit win of #72336 holds with windows on.
    const cursors = this.turnWindowCursors;
    const ask = {
      sessionId,
      turns: rest ? OLDER_REST_WINDOW_TURNS : OLDER_WINDOW_TURNS,
      cursor: cursors.before(sessionId, before),
      ...caps,
    };
    return this.sealedEvents({ ...ask, beforeSeq: before }, undefined, ask).then((result: any) => {
      cursors.note(sessionId, records(result?.events)[0]?.seq, result?.cursor);
      return windowReplyAsPage(result);
    });
  }
  /// Cursors of `turn-window-v1` replies (direct/turnWindow.ts), for the chat open now.
  private turnWindowCursors = new TurnWindowCursors();
  /// Whether older pages read whole-turn windows: the optional `boundedChatWindow` setting must be on and
  /// the daemon must offer `turn-window-v1` (#71241). Without either, the `beforeSeq` page and whole-chat
  /// scrollbar remain (snapshot `turnWindowHistory`).
  private pagesByTurnWindow(): boolean {
    return composerSettingsSnapshot().boundedChatWindow && this.capabilities?.has(TURN_WINDOW_CAPABILITY) === true;
  }
  /// After an older read, reads OLDER_AHEAD_PAGES ahead for `olderPage`; failed pages are
  /// reread on ask.
  private readOlderAhead(pagingEpoch: number): void {
    const sessionId = this.selectedSessionId;
    if (!sessionId || this.historyExhausted || !this.firstSeq || this.firstSeq <= 1 || !this.canPageOlder(pagingEpoch))
      return;
    const key = this.olderKey(sessionId, pagingEpoch);
    // Reuse only the next chain (trims move cursors; old pages mustn't pile up).
    const previous = this.olderAhead?.key === key ? this.olderAhead.pages : undefined;
    const pages = new Map<number, Promise<any>>();
    const ahead = { key, pages };
    this.olderAhead = ahead;
    // Past carried records (`olderCarry`).
    let before = this.olderCarryFor(sessionId, pagingEpoch)?.before ?? this.firstSeq;
    void (async () => {
      for (let read = 0; read < OLDER_AHEAD_PAGES; read++) {
        if (this.olderAhead !== ahead || !this.canPageOlder(pagingEpoch)) return;
        const asked = before;
        const page = previous?.get(asked) ?? this.olderPage(sessionId, asked, pagingEpoch);
        pages.set(asked, page);
        let result: any;
        try {
          result = await page;
        } catch {
          if (pages.get(asked) === page) pages.delete(asked);
          return;
        }
        const events = records(result?.events);
        if (result?.hasMore !== true || events.length === 0 || events[0]!.seq >= asked) return;
        before = events[0]!.seq;
      }
    })();
  }
  /// Reads `through`..`from` (exclusive), newest page first, in slots of OLDER_PAGE_RECORDS seqs,
  /// WINDOW_PARALLEL_PAGES at once; a byte-capped slot's gap is read page by page, so the result
  /// is contiguous. Undefined if stale (another chat, visit, held history or epoch).
  private async readWindow(
    sessionId: string,
    from: number,
    through: number,
    pagingEpoch: number,
    stale: () => boolean,
  ): Promise<{ pages: EventRecord[][]; before: number; more: boolean } | undefined> {
    const pages: EventRecord[][] = [];
    let before = from;
    let more = true;
    const take = (result: any) => {
      const page = records(result?.events).filter((event) => event.seq < before);
      if (page.length > 0) {
        pages.push(page);
        before = page[0]!.seq;
      }
      more = result?.hasMore === true && page.length > 0;
      return page.length > 0;
    };
    // A slot the gap read passed holds nothing below `before` yet proves nothing: skip it;
    // only an empty read at `before` ends.
    const takeSlot = (result: any) => {
      if (records(result?.events).some((event) => event.seq < before)) take(result);
    };
    // ends: take at `before` moves it or ends `more`
    while (more && before > through && before > 1) {
      const slots: number[] = [];
      // Slots down to one at or below `through`, holding the place's turn prompt.
      for (let top = before; slots.length < WINDOW_PARALLEL_PAGES && top > 1; top -= OLDER_PAGE_RECORDS) {
        slots.push(top);
        if (top <= through) break;
      }
      const results = await Promise.all(slots.map((top) => this.olderPage(sessionId, top, pagingEpoch)));
      if (stale()) return undefined;
      for (let slot = 0; slot < slots.length && more; slot++) {
        // Byte-capped gap: read it.
        // ends: `take` lowers `before` or ends `more`
        while (more && before > slots[slot]!) {
          const result = await this.olderPage(sessionId, before, pagingEpoch);
          if (stale()) return undefined;
          if (!take(result)) more = false;
        }
        // Empty read at `before` ends the window.
        if (more) (slots[slot] === before ? take : takeSlot)(results[slot]);
      }
    }
    return { pages, before, more };
  }
  /// The seq of the prompt of the turn the held rows open inside (an open's first page cut it, and
  /// the open drew the prompt from `turnOpener`), else undefined.
  private cutTurnOpener(): number | undefined {
    const opener = this.turnOpener;
    const first = this.events[0];
    if (!opener || !first || this.firstSeq === undefined || opener.seq >= this.firstSeq || startsTurn(first)) return;
    return opener.seq;
  }
  private canPageOlder(epoch = this.olderPagingEpoch): boolean {
    return !this.closed && epoch === this.olderPagingEpoch && this.socket?.readyState === WebSocket.OPEN;
  }
  private cancelOlderPaging(): void {
    this.olderPagingEpoch += 1;
    this.olderAhead = undefined;
    this.olderDelay.cancel();
    this.olderRetryAt = 0;
  }
  /// Whether the log holds records older than the held ones.
  private seqHistoryLeft(): boolean {
    return !this.historyExhausted && (this.firstSeq ?? 1) > 1;
  }

  /// Next older Claude Code transcript page's end, after log history; else undefined.
  private nativeBefore(): number | undefined {
    if (!this.extensions.includes("_acpmux/native_history") || this.seqHistoryLeft()) return undefined;
    const next = this.nativeNext?.epoch === this.historyEpoch ? this.nativeNext.before : this.nativeSeed?.before;
    return next !== undefined && next > 0 ? next : undefined;
  }

  private async fetchOlder(
    pagingEpoch = this.olderPagingEpoch,
    through?: number,
    _fill = false,
    rising = false,
  ): Promise<void> {
    if (!this.canPageOlder(pagingEpoch)) return;
    if (this.selectedSessionId && !this.seqHistoryLeft() && this.nativeBefore() !== undefined)
      return this.fetchNativeOlder();
    if (!this.selectedSessionId || !this.firstSeq || this.firstSeq <= 1 || this.historyExhausted) return;
    const sessionId = this.selectedSessionId;
    const generation = this.selectionGeneration;
    const epoch = this.historyEpoch;
    // Pre-rewind pages may hold lost records (`rewindEpoch`).
    const rewinds = this.rewindEpoch;
    // First drawn: a mid-turn open's opener.
    const drawnFrom = this.turnOpener?.seq ?? this.firstSeq;
    const opensOlderTurn = (event: EventRecord) => startsTurn(event) && event.seq < drawnFrom;
    // Keep the target's prior turn despite caps.
    const opensAbove = (event: EventRecord) => through !== undefined && startsTurn(event) && event.seq < through;
    const stale = () =>
      !this.canPageOlder(pagingEpoch) ||
      generation !== this.selectionGeneration ||
      this.selectedSessionId !== sessionId ||
      epoch !== this.historyEpoch ||
      rewinds !== this.rewindEpoch;
    // Publish each page on arrival; a long turn mustn't hide older records. Records before the
    // oldest turn start carry to the next ask (`olderCarry`); the last page keeps them (native
    // history can precede its first prompt).
    const key = this.olderKey(sessionId, pagingEpoch);
    let carried = this.olderCarryFor(sessionId, pagingEpoch);
    // bench/transcript-scroll-up.bench.ts SPLIT=1 only
    const trace = typeof window === "undefined" ? undefined : window.__cmuxOlderTrace;
    const publish = (read: EventRecord[], pageMore: boolean) => {
      trace?.("fold", performance.now(), -1);
      publishPage(read, pageMore);
      trace?.("published", performance.now(), -1);
    };
    const publishPage = (read: EventRecord[], pageMore: boolean) => {
      const older = carried ? [...read, ...carried.events] : read;
      carried = undefined;
      this.olderCarry = undefined;
      // Opened mid-turn: the prompt's page completes it, the rest waits (2026-11-03: reply
      // cut mid-sentence).
      const cutOpener =
        this.turnOpener && this.firstSeq !== undefined && this.turnOpener.seq < this.firstSeq
          ? this.turnOpener.seq
          : undefined;
      let start = pageMore ? older.findIndex(opensOlderTurn) : -1;
      if (start < 0 && pageMore && cutOpener !== undefined) start = older.findIndex((event) => event.seq >= cutOpener);
      const page = start > 0 ? older.slice(start) : older;
      if (page.length === 0) return;
      // Carry the read remainder; don't reread.
      if (start > 0)
        this.olderCarry = { key, before: older[0]!.seq, from: page[0]!.seq, events: older.slice(0, start) };
      // Page brings the cut held turn's start: refold once; inner pages use `foldOlder`, so a
      // long turn costs one refold.
      const completesCutTurn =
        this.events.length > 0 && !startsTurn(this.events[0]!) && page.some((event) => startsTurn(event));
      const touchesFence = this.touchesCompactionFence(page, this.events);
      this.events = prependOlderEventRecords(page, this.events);
      this.sawPrompts(page);
      // A forced result may fence a prompt drawn below: replay in order; merging can't.
      const crossesStop = page.some(
        (event) =>
          event.dir === "mux" &&
          event.kind === "turn_result" &&
          event.msg?.cancelForced === true &&
          typeof event.msg?.turnId === "string",
      );
      if (!completesCutTurn && !crossesStop && !touchesFence) this.foldOlder(page);
      else this.rebuildKeepingLiveState();
      this.historyExhausted = false;
      this.emit("history");
    };
    let more = true;
    let before = carried?.before ?? this.firstSeq;
    let windowed = false;
    let foundThrough = through === undefined;
    // Far jump: one read to target (`readWindow`).
    if (through !== undefined && through < before) {
      const window = await this.readWindow(sessionId, before, through, pagingEpoch, stale);
      if (!window || stale()) return;
      windowed = true;
      foundThrough = window.pages.some((page) => page.some(opensAbove));
      before = window.before;
      more = window.more;
      publish(window.pages.reverse().flat(), more);
    }
    // The held rows open inside a turn whose prompt the open drew (`turnOpener`): read back to that
    // prompt before drawing, so the turn lands whole in one step. A page at a time, each of the backfill's
    // 256 KB pages of a turn of big edits drew its own part of the turn's edited-files card above the
    // reader: five cards that counted up to the whole one over 1.6 s (a 3 MB turn of 300 KB edit records).
    // Only under drawn rows: the open's read before its first paint (no transcript tail yet) waits on
    // this ask, and must not wait on a whole turn.
    const cutAt = through === undefined && !carried && this.hasTranscriptTail() ? this.cutTurnOpener() : undefined;
    if (cutAt !== undefined && before > cutAt) {
      const read: EventRecord[][] = [];
      for (let pages = 0; more && before > cutAt && pages < CUT_TURN_PAGES; pages++) {
        if (!this.canPageOlder(pagingEpoch)) return;
        // Bounded at the prompt: the read holds the cut turn alone, never older turns.
        const result = await this.typed("_acpmux/events", {
          sessionId,
          afterSeq: cutAt - 1,
          beforeSeq: before,
          limit: OLDER_PAGE_RECORDS,
          maxBytes: OLDER_PAGE_BYTES,
          kinds: ["transcript", ...(this.localOrigin ? PRESET_APPROVAL_KINDS : [])],
        });
        if (stale()) return;
        const page = records(result?.events).filter((event) => event.seq < before && event.seq >= cutAt);
        if (page.length === 0) break;
        read.push(page);
        before = page[0]!.seq;
        // The bound ends a read at the prompt: what lies under it is the next ask's.
        if (result?.hasMore !== true) before = Math.min(before, cutAt);
        more = before > cutAt || cutAt > 1;
      }
      if (read.length > 0) {
        publish(read.reverse().flat(), more);
        windowed = true;
        foundThrough = before <= cutAt;
      }
    }
    // Reader asked: big page and read-ahead.
    const reading = rising || through !== undefined;
    // Pages may draw nothing (big pastes, long turns): read OLDER_PAGES_PER_ASK; moving
    // `historyFrom` makes the transcript ask again.
    for (let pages = 0; more && pages < OLDER_PAGES_PER_ASK && (!windowed || !foundThrough); pages++) {
      if (!this.canPageOlder(pagingEpoch)) return;
      const result = await this.olderPage(sessionId, before, pagingEpoch, !reading);
      trace?.("reply", performance.now(), -1);
      if (stale()) return;
      const page = records(result?.events);
      const pageMore = result?.hasMore === true && page.length > 0 && page[0]!.seq < before;
      publish(page, pageMore);
      more = pageMore;
      if (page.length > 0) before = Math.min(before, page[0]!.seq);
    }
    this.historyExhausted = !more || (this.firstSeq ?? 1) <= 1;
    if (this.historyExhausted) this.emit("history");
    // Older pages in: shed newest far below.
    this.shedNewerHeld();
    // Read ahead only while reading: idle chats skip 4 MiB.
    if (reading) this.readOlderAhead(pagingEpoch);
  }

  /// Pages older turns from the Claude Code transcript past `nativeBefore`, numbered below 1
  /// (oldest first, stable per cursor): they sort above logged records; `seqHistoryLeft` is false
  /// once one is held. Held duplicates drop; whole ended turns fold via `foldOlder`.
  private async fetchNativeOlder(): Promise<void> {
    const sessionId = this.selectedSessionId!;
    const generation = this.selectionGeneration;
    const epoch = this.historyEpoch;
    let before = this.nativeBefore();
    let mark = this.nativeNext?.epoch === epoch ? this.nativeNext.mark : this.nativeSeed?.mark;
    // A kept tail cut mid native turn (KEPT_EVENTS) drops; its page redraws it whole.
    const cut = this.events[0] !== undefined && this.events[0].seq < 1 && this.events[0].kind !== "turn_started";
    const whole = cut ? this.events.find((event) => event.seq >= 1 || event.kind === "turn_started") : this.events[0];
    const heldFrom = whole?.seq ?? Infinity;
    let older: EventRecord[] = [];
    for (let pages = 0; before !== undefined && before > 0 && pages < NATIVE_PAGES_PER_ASK; pages++) {
      let result: any;
      try {
        result = await this.request("_acpmux/native_history", { sessionId, before, mark }, 15_000);
      } catch (error) {
        // Old daemons/hosts, non-serving peers, or Web clients: stop paging, as at the first turn.
        const { code, reason } = (error ?? {}) as { code?: unknown; reason?: unknown };
        const unserved =
          code === METHOD_NOT_FOUND ||
          code === "transport.method_refused" ||
          reason === "transcriptRead.unsupported" ||
          reason === "transcriptRead.remote" ||
          reason === "transcriptRead.stale";
        if (!unserved) throw error;
        result = { events: [], before: 0 };
      }
      if (generation !== this.selectionGeneration || this.selectedSessionId !== sessionId) return;
      if (epoch !== this.historyEpoch) return;
      const page = records(result?.events).filter(
        (event) => typeof event?.seq === "number" && event.seq < 1 && event.seq < heldFrom,
      );
      older = [...page, ...older];
      const next = Number(result?.before);
      // Cursor goes back or ends; resumes chain on (hub/native_history_chain.rs).
      const olderTranscript = result?.olderTranscript !== undefined && result?.olderTranscript !== null;
      before = Number.isFinite(next) && next > 0 && (next < before || olderTranscript) ? next : 0;
      mark = typeof result?.mark === "string" ? result.mark : undefined;
      if (older.some(startsTurn)) break;
    }
    this.nativeNext = { epoch, before: before ?? 0, mark };
    if (cut) this.events = this.events.filter((event) => event.seq >= heldFrom);
    if (older.length > 0) {
      this.events = mergeEventRecords(older, this.events);
      this.sawPrompts(older);
    }
    if (cut) this.rebuildKeepingLiveState();
    else if (older.length > 0) this.foldOlder(older);
    this.emit("history");
  }

  /// Before `foldOlder`: each call a shed split (`splits`) gets a page row so its page records fold
  /// there, oldest first, not the held row; keyed by held row id. Routing starts at the
  /// call's opener (`routeSplitFills`): prompts clear `toolRows`; old turns reuse ids.
  private beginSplitFill(): Map<string, string> {
    const fills = new Map<string, string>();
    const current = this.rows.current;
    this.rows.current = undefined;
    try {
      for (const [id, split] of this.splits) {
        const row = split.kind === "tool" ? this.rows.get(id) : undefined;
        const item = row?.items?.[0];
        if (!row || split.kind !== "tool" || !item?.tool) continue;
        const { output: _held, earlierOutput: _cut, ...tool } = item.tool;
        const fill = `${id}\u0000earlier`;
        this.rows.set(fill, { ...row, id: fill, version: 1, items: [{ ...item, tool }] });
        fills.set(id, fill);
      }
    } finally {
      this.rows.current = current;
    }
    return fills;
  }

  /// Per older record: from a kept call's opener on, route its id to the page row.
  private routeSplitFills(fills: ReadonlyMap<string, string>, seq: number): void {
    for (const [id, fill] of fills) {
      const split = this.splits.get(id);
      if (split?.kind !== "tool" || seq < split.aside[0]!.seq) continue;
      if (this.toolRows.get(split.callId) !== fill) this.toolRows.set(split.callId, fill);
    }
  }

  /// After `foldOlder`, split rows take back the page's part: a call's oldest output precedes the
  /// held lines; the page's streaming reply (`pageReply`), already in the held reply, goes. Rows
  /// whose aside records the page reached redraw from held records (`splits`); output is whole once
  /// the page (`page`) holds the call's opener.
  private endSplitFill(
    fills: Map<string, string>,
    held: ReadonlyMap<string, AcpmuxRow>,
    page: ReadonlySet<number>,
    pageReply: string | undefined,
  ): void {
    const current = this.rows.current;
    this.rows.current = undefined;
    try {
      for (const [id, split] of this.splits) {
        const row = held.get(id);
        if (split.kind === "tool") {
          const fill = fills.get(id);
          const earlier = fill === undefined ? undefined : this.rows.get(fill)?.items?.[0]?.tool?.output;
          if (fill !== undefined) {
            this.rows.delete(fill);
            this.toolRowScopes.delete(fill);
            if (this.toolRows.get(split.callId) === fill) this.toolRows.delete(split.callId);
          }
          const item = row?.items?.[0];
          const opened = page.has(split.aside[0]!.seq);
          if (row && item?.tool && split.earlier) {
            const { earlierOutput: _cut, ...whole } = item.tool;
            const output = `${earlier ?? ""}${item.tool.output ?? ""}`;
            this.rows.set(id, {
              ...row,
              version: Math.max(row.version, this.rows.get(id)?.version ?? 0) + 1,
              items: [{ ...item, tool: { ...(opened ? whole : item.tool), output } }],
            });
            if (opened) split.earlier = false;
          } else if (row && this.rows.get(id) !== row) this.rows.set(id, row);
        } else {
          const continues =
            pageReply !== undefined &&
            pageReply !== id &&
            !held.has(pageReply) &&
            this.rows.get(pageReply)?.kind === "assistant";
          if (continues) {
            this.rows.delete(pageReply);
            for (const [messageId, rowIds] of this.messageRows)
              if (rowIds.includes(pageReply)) {
                const kept = rowIds.filter((rowId) => rowId !== pageReply);
                if (kept.length > 0) this.messageRows.set(messageId, kept);
                else this.messageRows.delete(messageId);
              }
          }
          if (row && this.rows.get(id) !== row) this.rows.set(id, row);
        }
        split.aside = split.aside.filter((event) => !page.has(event.seq));
        if (split.aside.length === 0) this.splits.delete(id);
      }
    } finally {
      this.rows.current = current;
    }
  }

  /// After `foldOlder`: a page-started reply whose later chunks are held (one acpmux segment) joins the
  /// held row; the page's text goes before it, keeping its id and node, never two rows.
  private joinStampedReplies(held: ReadonlyMap<string, AcpmuxRow>): void {
    const joins = this.stampedJoins;
    this.stampedJoins = new Map();
    if (joins.size === 0) return;
    const current = this.rows.current;
    this.rows.current = undefined;
    try {
      this.joinStampedRows(joins, held);
    } finally {
      this.rows.current = current;
    }
  }

  private joinStampedRows(joins: ReadonlyMap<string, string>, held: ReadonlyMap<string, AcpmuxRow>): void {
    for (const [from, into] of joins) {
      const page = this.rows.get(from);
      const kept = this.rows.get(into);
      if (held.has(from) || !held.has(into) || page?.kind !== "assistant" || kept?.kind !== "assistant") continue;
      this.rows.set(into, {
        ...kept,
        version: kept.version + 1,
        at: Math.min(page.at, kept.at),
        ...((page.turnStartedAtMs ?? kept.turnStartedAtMs) !== undefined && {
          turnStartedAtMs: page.turnStartedAtMs ?? kept.turnStartedAtMs,
        }),
        text: `${page.text ?? ""}${kept.text ?? ""}`,
      });
      this.rows.mergeChanges(from, into, this.rows.orderOf(from));
      this.rows.delete(from);
      this.replyChunkSeq.delete(from);
      const fromChunks = this.replyChunks.get(from);
      if (fromChunks) {
        const intoChunks = this.replyChunks.get(into) ?? [];
        this.replyChunks.set(into, [...fromChunks, ...intoChunks]);
        for (const chunk of fromChunks) this.chunkSeqRow.set(chunk.seq, into);
        this.replyChunks.delete(from);
      }
      if (this.lastReplyRow === from) this.lastReplyRow = into;
      if (this.lastNamedReply?.row === from) this.lastNamedReply = { ...this.lastNamedReply, row: into };
      for (const [messageId, rowIds] of this.messageRows)
        if (rowIds.includes(from)) {
          const rest = rowIds.filter((rowId) => rowId !== from);
          if (rest.length > 0) this.messageRows.set(messageId, rest);
          else this.messageRows.delete(messageId);
        }
    }
  }

  /// Hides trailing `agent_message_chunk` records named by `turn_result.errorChunkSeqs`: drops
  /// an assistant row when every chunk belonged to the error, or trims only those trailing chunks
  /// when earlier legitimate text preceded them in the same segment.
  private hideErrorChunks(seqs: number[]): void {
    const hide = new Set<number>(seqs);
    const affected = new Set<string>();
    for (const seq of hide) {
      this.suppressedErrorChunkSeqs.add(seq);
      const rowId = this.chunkSeqRow.get(seq);
      if (rowId !== undefined) affected.add(rowId);
      this.chunkSeqRow.delete(seq);
    }
    for (const rowId of affected) {
      const chunks = this.replyChunks.get(rowId);
      if (!chunks) continue;
      const remaining = chunks.filter((chunk) => !hide.has(chunk.seq));
      if (remaining.length === 0) {
        this.rows.delete(rowId);
        this.replyChunkSeq.delete(rowId);
        this.replyChunks.delete(rowId);
        if (this.lastReplyRow === rowId) this.lastReplyRow = undefined;
        if (this.streamingAssistant === rowId) {
          this.streamingAssistant = undefined;
          this.streamingAssistantMessageId = undefined;
        }
        if (this.streamingSegment?.row === rowId) this.streamingSegment = undefined;
        if (this.pausedReply?.row === rowId) this.pausedReply = undefined;
        if (this.lastNamedReply?.row === rowId) this.lastNamedReply = undefined;
        for (const [messageId, rowIds] of this.messageRows) {
          if (!rowIds.includes(rowId)) continue;
          const rest = rowIds.filter((id) => id !== rowId);
          if (rest.length > 0) this.messageRows.set(messageId, rest);
          else this.messageRows.delete(messageId);
        }
      } else {
        this.replyChunks.set(rowId, remaining);
        const existing = this.rows.get(rowId);
        if (existing?.kind === "assistant") {
          this.rows.set(rowId, {
            ...existing,
            version: existing.version + 1,
            text: remaining.map((chunk) => chunk.text).join(""),
            streaming: false,
          });
        }
      }
    }
  }

  /// Folds whole turns older than all held events above them without refolding held ones (cost
  /// per page, not history), keeping live state as the held events made it.
  private foldOlder(older: EventRecord[]): void {
    const live = {
      turnOpen: this.turnOpen,
      turnEndSeen: this.turnEndSeen,
      turnStartedAtMs: this.turnStartedAtMs,
      turnModelHeardAtMs: this.turnModelHeardAtMs,
      turnPromptAtMs: this.turnPromptAtMs,
      // Live prompt stays the held one.
      turnPrompt: this.turnPrompt,
      turnCompacts: this.turnCompacts,
      turnTokens: this.turnTokens,
      turnTokenSplit: this.turnTokenSplit,
      streamingAssistant: this.streamingAssistant,
      streamingAssistantMessageId: this.streamingAssistantMessageId,
      // Live `replySegment` survives the page.
      streamingSegment: this.streamingSegment,
      assistantCut: this.assistantCut,
      // A turn's claim checks mark the live chat's last reply, never an older page's.
      lastReplyRow: this.lastReplyRow,
      personCut: this.personCut,
      pausedReply: this.pausedReply,
      lastNamedReply: this.lastNamedReply,
      streamingActivity: this.streamingActivity,
      messageRows: this.messageRows,
      toolRows: this.toolRows,
      toolRowScopes: this.toolRowScopes,
      currentToolScope: this.currentToolScope,
      planCalls: this.planCalls,
      subagents: this.subagents,
      summary: this.summary,
      queue: this.queue,
      pendingPermission: this.pendingPermission,
      waitingPermissions: this.waitingPermissions,
      pendingSecret: this.pendingSecret,
      groupedPermissions: this.groupedPermissions,
      openQuestions: this.openQuestions,
      heldEdits: this.heldEdits,
      usage: this.usage,
      forkedAtSeq: this.forkedAtSeq,
      optimisticPromptRows: this.optimisticPromptRows,
      promptRowKeys: this.promptRowKeys,
      optimisticPromptTexts: this.optimisticPromptTexts,
      promptAccepts: this.promptAccepts,
      compactionHeardAt: this.compactionHeardAt,
      runningTurnId: this.runningTurnId,
      stopTurnId: this.stopTurnId,
      // Pages never move the compaction fence.
      retiredCompactionTurnId: this.retiredCompactionTurnId,
      retiredCompactionSeq: this.retiredCompactionSeq,
      compactionFenceSeq: this.compactionFenceSeq,
      // A pending Send now stays the live turn's.
      interrupting: this.interrupting,
      awaiting: this.awaiting,
    };
    // O(1) view of rows held prior to `foldOlder`: avoids cloning all held rows (10k+) on every
    // older page while preserving exact `has`/`get`/`delete` semantics for boundary joins and restores.
    const removedHeld = new Set<string>();
    const addedHeld = new Map<string, AcpmuxRow>();
    const rowsMap = this.rows;
    const hasHeld = (id: string): boolean => {
      if (removedHeld.has(id)) return false;
      if (addedHeld.has(id)) return true;
      if (rowsMap.prependedCreatedIds().has(id)) return false;
      return rowsMap.prependedSavedHeld().has(id) || rowsMap.has(id);
    };
    const held = {
      has: hasHeld,
      get(id: string) {
        if (removedHeld.has(id)) return undefined;
        if (addedHeld.has(id)) return addedHeld.get(id);
        if (rowsMap.prependedCreatedIds().has(id)) return undefined;
        return rowsMap.prependedSavedHeld().get(id) ?? rowsMap.get(id);
      },
      set(id: string, row: AcpmuxRow) {
        removedHeld.delete(id);
        addedHeld.set(id, row);
        return held;
      },
      delete(id: string) {
        const had = hasHeld(id);
        removedHeld.add(id);
        addedHeld.delete(id);
        return had;
      },
    } as unknown as Map<string, AcpmuxRow>;
    this.runningTurnId = undefined;
    this.turnOpen = false;
    this.turnEndSeen = false;
    this.turnStartedAtMs = undefined;
    this.turnModelHeardAtMs = undefined;
    this.turnPromptAtMs = undefined;
    this.turnPrompt = undefined;
    this.turnCompacts = false;
    this.turnTokens = undefined;
    this.turnTokenSplit = undefined;
    this.lastReplyRow = undefined;
    this.streamingAssistant = undefined;
    this.streamingAssistantMessageId = undefined;
    this.streamingSegment = undefined;
    this.assistantCut = false;
    this.personCut = false;
    this.pausedReply = undefined;
    this.lastNamedReply = undefined;
    this.streamingActivity = undefined;
    this.messageRows = new Map();
    this.toolRows = new Map();
    this.toolRowScopes = new Map();
    // Page records' turn is unknown until its prompt or start; never the live one.
    this.currentToolScope = undefined;
    this.planCalls = new Set();
    this.bgDoneTurns = new Map();
    this.subagents = new SubagentFold(this.subagentStops);
    // Pages replay persisted records: seed roots.
    seedRoots(this.subagents, this.summary);
    this.groupedPermissions = new Map();
    this.waitingPermissions = new Map();
    this.openQuestions = new Set();
    this.heldEdits = new Set();
    // Old prompts never settle sends.
    this.optimisticPromptRows = new Map();
    this.promptRowKeys = new Map();
    this.optimisticPromptTexts = new Map();
    this.promptAccepts = new Map();
    this.promptHolds = new Map();
    this.promptResends = new Map();
    this.compactionHeardAt = new Map();
    // Pre-fence pages reduce cleanly; `live` restores the fence afterward.
    this.retiredCompactionTurnId = undefined;
    this.retiredCompactionSeq = undefined;
    this.compactionFenceSeq = undefined;
    this.interrupting = undefined;
    this.awaiting = undefined;
    this.foldingBelow = this.firstSeq ?? Infinity;
    this.heldPromptRowKeys = live.promptRowKeys;
    this.presetApprovalRemoved.clear();
    const below = this.foldingBelow;
    let pageMade: readonly string[] | undefined;
    // Split calls get own rows (`beginSplitFill`); those temporary rows are never held rows.
    const fills = this.beginSplitFill();
    for (const fill of fills.values()) removedHeld.add(fill);
    const pageSeqs = new Set<number>();
    this.rows.beginPrepend(below);
    try {
      for (const event of [...older].sort((a, b) => a.seq - b.seq)) {
        if (this.splits.size > 0) pageSeqs.add(event.seq);
        if (fills.size > 0) this.routeSplitFills(fills, event.seq);
        this.firstSeq = Math.min(this.firstSeq ?? event.seq, event.seq);
        this.reduce(event);
      }
    } finally {
      // Read only the page's rows.
      pageMade = this.rows.prependedRows();
      this.rows.endPrepend();
      this.foldingBelow = undefined;
      this.heldPromptRowKeys = undefined;
    }
    this.endSplitFill(fills, held, pageSeqs, this.streamingAssistant);
    this.joinStampedReplies(held);
    if (this.streamingAssistant && this.streamingAssistant !== live.streamingAssistant) {
      this.endAssistantSegment();
    }
    // A split call (completion held, opener paged) keeps the held row, drops the page's copy;
    // page-only calls stay. Capture page rows before restoring `toolRows` (reset per prompt;
    // ids recur across turns).
    const pageToolRows: { callId: string; rowId: string; item: AcpmuxActivity; scope?: string }[] = [];
    for (const rowId of new Set(pageMade)) {
      const row = this.rows.get(rowId);
      if (!row || held.has(rowId) || row.kind !== "activity") continue;
      for (const item of row.items ?? []) {
        if (item.tool) pageToolRows.push({ callId: item.tool.id, rowId, item, scope: this.toolRowScopes.get(rowId) });
      }
    }
    const pageMessageRows = new Map<string, string[]>();
    for (const [messageId, rowIds] of this.messageRows)
      pageMessageRows.set(
        messageId,
        rowIds.filter((rowId) => !held.has(rowId)),
      );
    this.timeTurnsOpenedAbove(below);
    this.sinceStale = true;
    // Held compactions resume those the page left open, in order (`compaction` above). A held
    // running note continues one left running or noted failed yet ongoing (forced Stop, account
    // switch between turns), if heard in time. A held end with nothing open ends the latest open
    // compaction on its start row; the held row goes.
    // Held compaction's first-record state; undefined if not held.
    const openedAs = (row: AcpmuxRow) => {
      const opening = this.events.find((event) => event.seq === row.seq);
      return opening ? compactionOf(sessionUpdate(opening))?.state : undefined;
    };
    const openRows = () =>
      this.rows
        .compactionRows()
        .filter(
          (row) => !held.has(row.id) && (row.compaction?.state === "running" || row.compaction?.inferred === true),
        );
    let continued = false;
    for (const next of this.rows
      .compactionRows()
      .filter((row) => held.has(row.id))
      .sort((a, b) => (a.seq ?? 0) - (b.seq ?? 0))) {
      // A held compaction behind the fence never joins a pre-fence page row.
      if (live.compactionFenceSeq !== undefined && (next.seq ?? 0) >= live.compactionFenceSeq) continue;
      const opened = openedAs(next);
      if (opened === undefined) continue;
      if (opened === "running") {
        if (continued) continue;
        continued = true;
        const onTime = openRows()
          .filter((row) => row.turnId === undefined || next.turnId === undefined || row.turnId === next.turnId)
          .filter((row) => next.at - (this.compactionHeardAt.get(row.id) ?? -Infinity) <= COMPACTION_REPEAT_WINDOW)
          .sort((a, b) => (b.seq ?? 0) - (a.seq ?? 0));
        const [into, ...rest] = onTime;
        for (const row of rest) this.rows.delete(row.id);
        // Joined at its start row so older pages find the earliest note.
        if (into?.compaction && next.compaction) {
          const turnId = next.turnId ?? into.turnId;
          const joined: AcpmuxRow = {
            ...into,
            ...(turnId ? { turnId } : {}),
            version: Math.max(into.version, next.version) + 1,
            compaction:
              next.compaction.state === "running" ? stillRunning(into.compaction, next.compaction) : next.compaction,
          };
          const heard = live.compactionHeardAt.get(next.id);
          live.compactionHeardAt.delete(next.id);
          if (heard !== undefined) live.compactionHeardAt.set(into.id, heard);
          this.rows.mergeChanges(next.id, into.id, this.rows.orderOf(next.id));
          held.delete(next.id);
          this.rows.delete(next.id);
          // The held events' row now: what they said of it stands.
          held.set(into.id, joined);
          this.rows.set(into.id, joined);
        }
        continue;
      }
      const open = openRows()
        .filter((row) => row.turnId === undefined || next.turnId === undefined || row.turnId === next.turnId)
        .sort((a, b) => (b.seq ?? 0) - (a.seq ?? 0))[0];
      if (!open || !next.compaction) continue;
      this.rows.set(open.id, { ...open, version: open.version + 1, compaction: next.compaction });
      this.rows.mergeChanges(next.id, open.id, this.rows.orderOf(next.id));
      held.delete(next.id);
      this.rows.delete(next.id);
    }
    // Uncontinued running: noted failed, like a next turn.
    for (const row of openRows())
      if (row.compaction?.state === "running")
        this.rows.set(row.id, {
          ...row,
          version: row.version + 1,
          compaction: { ...row.compaction, state: "failed", inferred: true },
        });
    // Held background-shell ends move onto their call's row, now loaded; own row goes.
    for (const row of this.rows.backgroundTaskRows())
      if (
        held.has(row.id) &&
        row.backgroundTask &&
        this.markBackgroundCall(row.backgroundTask, row.at, this.rows.orderOf(row.id))
      ) {
        held.delete(row.id);
        this.rows.delete(row.id);
      }
    // A fork older than every held event is only in this page.
    const forkedAtSeq = live.forkedAtSeq ?? this.forkedAtSeq;
    // Page rows keep `?message=<id>` links to older messages working (links.ts); live entries win.
    const messageRows = new Map([...this.messageRows, ...live.messageRows]);
    // Keep progress of ended agents from history without overwriting newer live values.
    for (const agent of this.subagents.all()) {
      if (!live.subagents.progressSource.has(agent.id)) live.subagents.progressSource.updateAgent(agent);
    }
    Object.assign(this, live, {
      forkedAtSeq,
      messageRows,
      toolRowScopes: new Map(live.toolRowScopes),
      currentToolScope: live.currentToolScope,
    });
    // Message ids persist across chunks: join only the boundary pair, keeping cuts within sides.
    for (const [messageId, pageIds] of pageMessageRows) {
      const liveIds = live.messageRows.get(messageId) ?? [];
      const pageId = [...pageIds].reverse().find((rowId) => this.rows.get(rowId)?.kind === "assistant");
      const liveId = liveIds.find((rowId) => this.rows.get(rowId)?.kind === "assistant");
      if (!pageId || !liveId || pageId === liveId) continue;
      const pageRow = this.rows.get(pageId);
      const liveRow = this.rows.get(liveId);
      if (!pageRow?.text || !liveRow?.text || pageRow.at > liveRow.at) continue;
      this.rows.set(liveId, {
        ...liveRow,
        version: Math.max(pageRow.version, liveRow.version) + 1,
        text: `${pageRow.text}${liveRow.text}`,
      });
      this.rows.delete(pageId);
      this.messageRows.set(
        messageId,
        (this.messageRows.get(messageId) ?? []).filter((rowId) => rowId !== pageId),
      );
    }
    // Lookup only held rows whose tool call id appears in `pageToolRows` via OrderedRows index:
    // O(page tools), zero full-history scans even in 20k-row chats.
    type HeldTool = { rowId: string; tool: NonNullable<AcpmuxActivity["tool"]>; scope?: string };
    const heldTools = new Map<string, HeldTool[]>();
    const heldToolsByCall = new Map<string, HeldTool[]>();
    if (pageToolRows.length > 0) {
      const wantedCalls = new Set<string>();
      for (const entry of pageToolRows) wantedCalls.add(entry.callId);
      for (const callId of wantedCalls) {
        for (const row of this.rows.rowsForToolCall(callId)) {
          if (!held.has(row.id)) continue;
          const scope = this.toolRowScopes.get(row.id);
          for (const entry of row.items ?? []) {
            if (entry.tool?.id !== callId) continue;
            const key = `${callId}\u0000${scope ?? ""}`;
            const held_ = { rowId: row.id, tool: entry.tool, scope };
            const list = heldTools.get(key) ?? [];
            list.push(held_);
            heldTools.set(key, list);
            const byCall = heldToolsByCall.get(callId) ?? [];
            byCall.push(held_);
            heldToolsByCall.set(callId, byCall);
          }
        }
      }
    }
    for (const { callId, rowId, item, scope } of pageToolRows) {
      const liveRowId = live.toolRows.get(callId);
      const pageTool = item.tool;
      if (!pageTool) continue;
      const compatible = (left: typeof pageTool | undefined, right: typeof pageTool | undefined) =>
        left?.title === right?.title ||
        left?.title === callId ||
        right?.title === callId ||
        (left?.command !== undefined && left.command === right?.command);
      const scopeMatches = (candidateScope: string | undefined) =>
        scope === undefined || candidateScope === undefined || scope === candidateScope;
      const candidates = [
        ...(liveRowId
          ? [
              {
                rowId: liveRowId,
                row: this.rows.get(liveRowId),
                tool: this.rows.get(liveRowId)?.items?.find((entry) => entry.tool?.id === callId)?.tool,
                scope: live.toolRowScopes.get(liveRowId),
              },
            ]
          : []),
        ...(heldTools.get(`${callId}\u0000${scope ?? ""}`) ?? []),
        ...(scope === undefined ? (heldToolsByCall.get(callId) ?? []) : []),
      ];
      const seenCandidates = new Set<string>();
      const match = candidates
        // Every candidate's row as it stands now: held rows stay in `rows` through the fold.
        .map((candidate) => ({
          ...candidate,
          row: this.rows.get(candidate.rowId),
          key: `${candidate.rowId}\u0000${candidate.tool?.id ?? callId}`,
        }))
        .filter((candidate) => {
          if (seenCandidates.has(candidate.key)) return false;
          seenCandidates.add(candidate.key);
          return true;
        })
        .find(
          ({ rowId: candidateId, row: candidateRow, tool, scope: candidateScope }) =>
            candidateId !== rowId &&
            candidateRow !== undefined &&
            tool !== undefined &&
            candidateRow.at >= (this.rows.get(rowId)?.at ?? 0) &&
            scopeMatches(candidateScope) &&
            compatible(pageTool, tool),
        );
      if (match) {
        const pageRow = this.rows.get(rowId);
        if (pageRow?.items) {
          const remaining = pageRow.items.filter((entry) => entry !== item);
          if (remaining.length === 0) this.rows.delete(rowId);
          else
            this.rows.set(rowId, {
              ...pageRow,
              version: pageRow.version + 1,
              items: remaining,
              toolCount: remaining.filter((entry) => entry.kind === "tool").length,
            });
        }
        const retainedRow = this.rows.get(match.rowId);
        if (retainedRow?.items) {
          const retainedItems = retainedRow.items.map((entry) => {
            if (entry.tool?.id !== callId) return entry;
            return {
              ...entry,
              tool: {
                ...withAwaitingCall(entry.tool, false),
                title: entry.tool.title === callId ? pageTool.title : entry.tool.title,
                kind: entry.tool.kind ?? pageTool.kind,
                inputSummary: entry.tool.inputSummary ?? pageTool.inputSummary,
                command: entry.tool.command ?? pageTool.command,
                description: entry.tool.background
                  ? (pageTool.description ?? backgroundCallLabel(entry.tool, pageTool.command))
                  : (entry.tool.description ?? pageTool.description),
                locations: entry.tool.locations ?? pageTool.locations,
                startedAt: entry.tool.startedAt ?? pageTool.startedAt,
              },
            };
          });
          this.rows.set(match.rowId, { ...retainedRow, version: retainedRow.version + 1, items: retainedItems });
        }
        this.toolRows.set(callId, match.rowId);
        continue;
      }
      if (!this.toolRows.has(callId)) this.toolRows.set(callId, rowId);
      if (scope !== undefined) this.toolRowScopes.set(rowId, scope);
    }
    // Older turns end on own result (live typing row stays); `drawRunChanges` model lines and
    // merged approvals stay gone. Only held rows touched/deleted during `beginPrepend` can be missing.
    for (const [id, row] of this.rows.prependedSavedHeld())
      if (
        !removedHeld.has(id) &&
        !this.rows.has(id) &&
        !this.presetApprovalRemoved.has(id) &&
        (row.kind !== "sessionStart" || this.runChangeRows.has(id))
      )
        this.rows.set(id, row);
    this.presetApprovalRemoved.clear();
    // A held page's prompt whose cancel only this page holds goes on, so the turn isn't stopped.
    if (this.continuations.size > 0) {
      for (const event of this.events) {
        const promptId = event.kind === "user_message" ? event.msg?.promptId : undefined;
        if (typeof promptId !== "string" || !this.continuations.has(promptId)) continue;
        const row = this.rows.get(this.promptRowKeys.get(promptId) ?? `user-${event.seq}`);
        if (row && !row.continues) this.rows.set(row.id, { ...row, continues: true, version: row.version + 1 });
      }
    }
  }
  /// onclose skips a let-go socket; settle here.
  close(): void {
    clearTimeout(this.foldShed);
    this.foldShed = undefined;
    this.browserSignInWatch?.();
    this.browserSignInWatch = undefined;
    if (this.promptStartTimer !== undefined) clearTimeout(this.promptStartTimer);
    this.promptStartTimer = undefined;
    this.raceListeners.clear();
    this.pendingPeerTrust = undefined;
    this.refusedPeerTrust = undefined;
    this.presence.detached();
    // First, while readable: keep the chat warm for the next tab, host-side only; a tail in this
    // page's map would draw in the next client.
    this.rememberCurrentTail(false);
    this.chatRows.dispose();
    this.replayMode = false;
    this.fedMode = false;
    this.closed = true;
    this.toastSink = undefined;
    this.promptIndex?.cancel?.();

    clearTimeout(this.hiddenDraw);
    clearTimeout(this.otherChatsDraw);
    clearTimeout(this.stopStallTimer);
    this.stopStallTimer = undefined;
    this.stopStallOwed = undefined;
    this.stopQuietWatch();
    this.frameRequest?.cancel?.();
    this.frameRequest = undefined;
    this.cancelTrustStart?.();

    for (const gone of this.resendWaits.keys()) gone();
    // sendNow's slow/failed deadlines would fire on a gone pane and closed socket.
    for (const { timers } of this.deliveries.values()) timers.forEach(clearTimeout);
    for (const { timer } of this.selfResends.values()) clearTimeout(timer);
    this.selfResends.clear();
    this.cancelOlderPaging();
    const hold = this.snapshotHold;
    if (hold) clearTimeout(hold.timer);
    this.snapshotHold = undefined;
    hold?.release();
    // Rows and cursor for the next client.
    this.sessionPages.keep();
    this.sessionPages.stop();
    this.cancelHiddenTrim();
    clearTimeout(this.readAheadTimer);
    this.readAheadTimer = undefined;
    this.readAheadQueue = [];
    this.warmIdle?.();
    this.warmIdle = undefined;
    this.warmedRows.clear();
    this.warmedTails.clear();
    this.hoverReads.stop();
    this.shareOnRead.clear();
    clearTimeout(this.sessionReread);
    this.sessionReread = undefined;
    clearTimeout(this.peerRowsRead);
    this.peerRowsRead = undefined;
    clearTimeout(this.missingRecheck);
    this.missingRecheck = undefined;
    this.clearStop();
    this.stoppingEnded();
    this.stopPageListeners();
    if (this.reconnectTimer !== undefined) window.clearTimeout(this.reconnectTimer);
    this.reconnectTimer = undefined;
    if (this.daemonLivenessTimer !== undefined) clearTimeout(this.daemonLivenessTimer);
    this.daemonLivenessTimer = undefined;
    this.permissions.disconnected();
    this.socket?.close();
    this.socket = undefined;
    this.rejectPending();
  }
  private stopPageListeners(): void {
    this.stopWantAll?.();
    this.stopWantAll = undefined;
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.scrollHold?.();
    this.scrollHold = undefined;
    this.scrollStorm.release();
    this.stopAttention?.();
    this.stopAttention = undefined;
    if (typeof window !== "undefined") {
      window.removeEventListener("pagehide", this.pageWentAway);
      window.removeEventListener("online", this.cameOnline);
    }
  }
  private rejectPending(): void {
    // Count gone with the link; stop busy retries.
    this.budget.reset();
    for (const request of this.pending.values()) {
      if (request.timer) clearTimeout(request.timer);
      // Timeout code kept; `reason` marks a closed link (backgroundNotice.ts).
      request.reject(
        Object.assign(new Error(translate("error.interrupted")), {
          code: "native.timed_out",
          origin: "native",
          reason: "interrupted",
          // Link lost (`lostPrompt.ts`).
          interrupted: true,
        }),
      );
    }
    this.pending.clear();
    this.waitingRequests = 0;
    this.daemonWaitingSince = undefined;
    this.daemonProbe = undefined;
    if (this.daemonLivenessTimer !== undefined) clearTimeout(this.daemonLivenessTimer);
    this.daemonLivenessTimer = undefined;
    this.resetRequestCheck();
  }
}

/// A pick's gesture ticket param, if any.
/// One-prompt gesture reservation; no trusted AppKit event, no ticket.
/// Newest send tickets (`boundSendTickets`); one per send.
/// Local fence: never sent, so cleanup may free the Cloud turn claim.
/// Held by `sendHold`: `@computer-use` before it's ready (CMUX-682).
const COMPUTER_USE_HELD = "computer_use_held";

function staleContinuation(): Error & { code: string } {
  return Object.assign(new Error(translate("error.notOpen")), { code: "transport.continuation_changed" });
}

const BOUND_SEND_TICKETS_KEPT = 16;

const reservePromptGesture = (promptId: string, sessionId?: string): Promise<string | undefined> => {
  try {
    return postNative<{ ticket?: string }>("transport.gesture", {
      intent: { method: "session/prompt", params: { promptId, ...(sessionId ? { sessionId } : {}) } },
    }).then(
      (reply) => reply?.ticket,
      () => undefined,
    );
  } catch {
    // No native host (tests): relay anyway; no ticket keeps the gesture guard on.
    return Promise.resolve(undefined);
  }
};

const gestureMeta = (ticket?: string) => (ticket ? { _meta: { cmuxGesture: ticket } } : {});

/// No-start cause: launcher, else model probe.
/// Untrusted folder (`trust_gate.rs`).
/// Trust-replay copy (``failedPromptCopies``).
export type FailedPromptCopy = {
  rowId: string;
  input: string;
  attachments: ComposerAttachment[];
  promptId?: string;
};

/// Visible: WebKit `hidden` = off-window, hidden or occluded.
/// `P~resume-n` runs for `P` (hub/auto_resume.rs `SUFFIX`).
export function promptRoot(promptId: string): string {
  return promptId.replace(/~resume-\d+$/, "");
}

/// `SessionSummary::transcript_seq`, if sent.
function transcriptSeq(session: Session | undefined): number | undefined {
  const seq = session?.transcriptSeq;
  return typeof seq === "number" && Number.isFinite(seq) ? seq : undefined;
}

function pageShown(): boolean {
  return typeof document === "undefined" || !isPageHidden(document);
}

/// Page shown and hand on it lately (attention.ts); acpmux's `visible`, else turn ends unread.
function readerHere(): boolean {
  return pageShown() && (pageAttention()?.present() ?? true);
}

/// Lost records before a `prev` (`Conn::stream_prev`)? Page has `lastSeq` (0: none), heard `heard`.
export function streamLost(prev: unknown, lastSeq: number, heard: number): prev is number {
  return (
    typeof prev === "number" && Number.isSafeInteger(prev) && prev > 0 && lastSeq > 0 && prev > Math.max(lastSeq, heard)
  );
}

/// Lag read start: cursor, or the notice's `afterSeq` if older. A `quietHidden` chat gets
/// no `session/update` but turn ends/status still move the cursor; `_acpmux/lagged {reason:
/// "hidden", afterSeq}` marks the first missed (server/view.rs); `fetchMissedEvents` dedups by seq.
export function lagCursor(params: unknown, lastSeq: number): number {
  const afterSeq = (params as { afterSeq?: unknown } | null | undefined)?.afterSeq;
  return typeof afterSeq === "number" && Number.isFinite(afterSeq) && afterSeq >= 0
    ? Math.min(lastSeq, afterSeq)
    : lastSeq;
}

/// Daemon predates the method.
const METHOD_NOT_FOUND = -32601;
/// Image absent (hub/prompt_images.rs) or invalid id; never retry.
const ATTACHMENT_GONE = new Set<unknown>([-32002, -32602]);

export const MAX_NOT_ALLOWLISTED = 256;
/// Host-refused methods, warned once each.
const notAllowlisted = new Set<string>();
/// `transport.method_refused`: missing allowlist entry (AcpmuxPaneMethods.swift, policy.json), a
/// bug; warn once per method.
function warnIfNotAllowlisted(method: string, error: unknown): void {
  if (!(error instanceof AcpmuxRpcError) || !refusedByHost(error) || error.code !== "transport.method_refused") return;
  if (notAllowlisted.has(method)) {
    notAllowlisted.delete(method);
    notAllowlisted.add(method);
    return;
  }
  if (notAllowlisted.size >= MAX_NOT_ALLOWLISTED) {
    const oldest = notAllowlisted.keys().next().value;
    if (oldest !== undefined) notAllowlisted.delete(oldest);
  }
  notAllowlisted.add(method);
  console.warn(`cmux: the host refused ${method}: it is not on the agent pane's relay allowlist`);
}

export function notAllowlistedCountForTest(): number {
  return notAllowlisted.size;
}

export function warnIfNotAllowlistedForTest(method: string, error: unknown): void {
  warnIfNotAllowlisted(method, error);
}

export function resetNotAllowlistedForTest(): void {
  notAllowlisted.clear();
}

/// Host-made: `_cmux/*` keys (AgentPaneTransport+QuestionKeys.swift), `host_queue_full` lag
/// (AcpmuxPaneShedding.swift). Not daemon liveness.
function hostNotification(notification: Notification): boolean {
  const method = notification.method;
  if (typeof method !== "string" || method.startsWith("_cmux/")) return true;
  return method === "_acpmux/lagged" && notification.params?.reason === "host_queue_full";
}

/// Host refusals of the probe method itself.
const probeRefusals = new Set(["remote.unsupported", "transport.method_refused", "native.unsupported"]);

/// Host refused (`data.origin: "native"`).
function refusedByHost(error: AcpmuxRpcError): boolean {
  const data = error.data && typeof error.data === "object" ? (error.data as Record<string, unknown>) : undefined;
  return data?.origin === "native";
}

/// Turn time starts at its prompt, or a self-run turn's line (`bgDoneStarted`), not an earlier
/// prompt (Leo, 2026-11-25: "this is extremely strange").
function opensTurn(row: AcpmuxRow): boolean {
  return (row.kind === "user" && !continuesTurn(row)) || row.kind === "backgroundTurn";
}

function keptTurnFinished(summary: Record<string, unknown> | undefined): boolean {
  return (
    summary?.status === "idle" &&
    !summary.watching &&
    summary.queuePaused !== true &&
    (summary.turn === undefined || hostTurnState(summary) === "ended")
  );
}

const keptStoreTurnEnds = new WeakMap<readonly AcpmuxRow[], AcpmuxRow[]>();

function withKeptStoreTurnEnd(rows: AcpmuxRow[], turnId: string): AcpmuxRow[] {
  const cached = keptStoreTurnEnds.get(rows);
  if (cached) return cached;
  let lastAt = 0;
  let toolCount = 0;
  let hasWork = false;
  let start: AcpmuxRow | undefined;
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "turnSummary") return rows;
    if (row.kind === "user" && !continuesTurn(row)) {
      if (row.pending || row.failed || row.turnId !== turnId) return rows;
      start = row;
      break;
    }
    if (row.at > lastAt) lastAt = row.at;
    if (row.kind === "activity") {
      hasWork = true;
      for (const item of row.items ?? []) if (item.tool !== undefined) toolCount += 1;
    }
  }
  start ??= rows[0];
  if (!hasWork || !start) return rows;
  const at = Math.max(start.at, lastAt);
  const result: AcpmuxRow[] = [
    ...rows,
    {
      id: `summary-kept-store-row-${turnId}`,
      turnId,
      version: 1,
      at,
      kind: "turnSummary",
      durationMs: at - start.at,
      toolCount,
      status: "completed",
    },
  ];
  keptStoreTurnEnds.set(rows, result);
  return result;
}
