import type { BrowserWorkspaces } from "./browser/workspaces";
import type { ApprovedPlan } from "./approvedPlan";
import { experimentArm } from "../../experiments/experiment";
import type { PromptHeads } from "./promptHeads";
import { nextStepCardHeight, permissionCardHeight } from "./permissions/cardHeight";
/// Pure-JS estimated text entry (replaces OffscreenCanvas/pretext measurement; real DOM heights are
/// measured by TanStack Virtual's `measureElement`).
export type PreparedText = { readonly text: string };
/// Kept for compatibility with tests that verify bounded text estimation bookkeeping.
export const PREPARED_TEXT_CHARS = 250_000;
let preparedTextChars = 0;
export function notePreparedText(length: number, clear?: () => void): boolean {
  preparedTextChars += length;
  if (preparedTextChars <= PREPARED_TEXT_CHARS) return false;
  preparedTextChars = 0;
  clear?.();
  return true;
}
import type { SentFrom } from "./conversation/sentFromHarness";
import type { PeerLinkDetail } from "./linkState";
import type { ComposerStatus } from "./composerStatusModel";
import { BUBBLE } from "./transcriptSpacing";
import {
  footerAfter,
  gridLength,
  MARK_FOOTER,
  MARK_FOOTER_ROW,
  MARK_LIVE_STEP,
  MARK_LIVE_THOUGHT,
  MARK_CARD,
  MARK_STATUS,
  MARK_STEP,
  MARK_OPENS_TURN,
  MARK_HEADS_TURN,
  MARK_TOPS_TURN,
  MARK_WORKED,
  rowMark,
  gridScale,
  restBand,
  tailGap,
  TRANSCRIPT_RUN_GAP,
  TRANSCRIPT_FOOTER_CONTROL,
  TRANSCRIPT_INNER_GAP,
  TRANSCRIPT_LINE_ROW,
  transcriptLineRow,
  liveStepHeight,
  transcriptGap,
} from "./transcriptGrid";
import type { MachineResources } from "./machineResources";
import type { PeerGroup } from "./environments";
import type { AutoResumeStatus } from "./autoResumeStatus";
import type { AutoSession } from "./autoSession/autoSession";
import type { CapacityWaitState } from "./capacityWait";
import type { VideoInfo } from "./composer/videoAttachments";
import type { AttachmentSource } from "./attachments";
import type { HarnessIconSpec } from "../shared/harnessIcons";
import type { ChatOpenRefusal, ChatUnavailable } from "./chatUnavailable";
import type { ChatPresence, Participant } from "./multiplayer/participants";
import { editedPaths } from "./toolPaths";
import type { PermissionClientState } from "./permissions/protocol";
import type { AgentQuestion } from "./question/model";
import type { NextStepAsk } from "./conversation/nextStepAsk";
import { webSources } from "./conversation/webSourceList";
import { isRunPart } from "./conversation/runPartId";
import { keptPrefix, keptSuffix } from "./conversation/prefixFlatMap";
import { LayoutCarry, layoutWork } from "./conversation/layoutCarry";
import { disclosureRevision } from "./conversation/disclosureStore";
import { outputTail, stripAnsi } from "./conversation/toolOutputModel";
import { callPreviewLines } from "./conversation/callPreviewLines";
import type { WatchedAsk } from "./needsYou/model";
import type { PermissionDecision } from "./permissions/record";
import type { HandoffClientState } from "./handoff/client";
import type { SessionUsageStats } from "./usageStats";
import type { Enforcement } from "./handoff/protocol";
import type { SlashCommand } from "./slashCommands";
import type { SummaryCheckpoint } from "./changes/turnCheckpointSource";
import type { IncomingMessage, IncomingPrompt } from "./conversation/incomingMessage";
import type { InboxNotice } from "./conversation/inboxNotice";
import type { HookRun } from "./conversation/hookRun";
import { MEMORY_OFFER, memoryCardState, type MemoryOffer } from "./conversation/memoryInbox";
import { PRESET_APPROVAL, type PresetApproval } from "./conversation/presetApproval";
import type { TurnCopyPart } from "./conversation/turnCopy";
import type { LiveWait } from "./conversation/liveWait";
import type { GitHubConnectNeed } from "./conversation/githubConnect";
import { appHref, linkHref, safeHref } from "./replyHref";
import type { ShellRun } from "./shell/shellRuns";
import { SUBAGENTS, type Subagent } from "./subagents/subagent";
import { BACKGROUND_TURN } from "./conversation/backgroundTurns";
import { TASK_LINE, type StartedTask } from "./conversation/taskLineKind";
import type { SubagentRetryNotice } from "./subagents/retryState";
import {
  isRunGroup,
  SUBAGENT_DONE,
  SUBAGENT_STARTED,
  SUBAGENT_EMPTY,
  SUBAGENT_ROW,
  WORKFLOW_CARD,
} from "./subagents/subagentRows";
import type { ComposerAttachment } from "./attachments";
import { STARTED_SESSIONS, type StartedSession, hasStatusLine } from "./started/startedSessions";
import { PLAN_BUILD_KIND, planBuildHeight, type PlanBuild } from "./planBuild/planBuild";
import {
  COLLAPSED_PROMPT_LINES,
  PASTE_FROM_HEIGHT,
  PROMPT_MORE_HEIGHT,
  type PasteRange,
  HUGE_PROMPT_HEAD_CHARS,
  collapsedPromptHeight,
  drawnBody,
  hasHugeTypedPart,
  isHugePrompt,
  promptHead,
  recordedBody,
} from "./conversation/promptCollapse";
import { sentPasteJoin } from "./conversation/sentPasteJoin.experiment";
import { attachmentOnlyPrompt, bubbleLayout, stripAttachments } from "./conversation/bubbleParts";
import { composerSettingsSnapshot } from "./composerSettings";
import { isPromptMarkdown } from "./conversation/promptMarkdown";
import { sentUIPick, sentUIPickSegments, type SentPromptSegment } from "./conversation/sentUIPickModel";
import { linkedImagePath, sentImageSize, sentVideoSize } from "./conversation/userBubbleModel";
import { sentVideoOf, sentVideosOf } from "./conversation/sentVideos";
import { fileSizeLabel, shownFileSize } from "./fileAttachmentModel";
import { mcpCall } from "./conversation/mcpCalls";
import { hidesEveryCall, visibleToolItems } from "./conversation/mcpPresentation";
import { subsessionCall } from "./conversation/subsessionCalls";
import { agentMessage } from "./conversation/agentMessages";
import type { ChatTool } from "./summary/chatTools";
import type { TaskGoal } from "./goal";
import { MessagePlacement } from "./conversation/messagePlacement";
import { isVisiblyEmptyMessage } from "./conversation/visibleMessage";
import {
  geometryFromArrays,
  geometryFromIndex,
  geometryOf,
  type IndexedLayoutGeometry,
  type LayoutGeometry,
} from "./conversationGeometry";
import { PASS_MARK, PlacedHeightIndex } from "./placedHeightIndex";

export type { HeightChange, IndexedLayoutGeometry, LayoutGeometry } from "./conversationGeometry";
export { applyHeightChanges, geometryFromHeights, geometryFromIndex } from "./conversationGeometry";

/** How a background shell ended (acpmux `background_task_update`, cx-ncc.84). */
export type AcpmuxBackgroundTask = {
  toolCallId: string;
  command: string;
  /// The helper or subagent that started this shell, when identified.
  ownerId?: string;
  ownerTitle?: string;
  /// The call's description, kept as a compact activity label.
  description?: string;
  startedAt?: number;
  endedAt?: number;
  state: "completed" | "failed" | "stopped";
  reason?: string;
  /// Claude Code's own summary of how it ended (its task notification).
  summary?: string;
  /// Exit code when reported (Codex; acpmux reads Claude Code's from its summary).
  exitCode?: number;
};

/// A shell call's background life, on the call that started it (direct.ts `markBackgroundCall`):
/// running, then how and when (epoch ms) it ended. Drawn in its "Ran" row (conversation/BackgroundMark.tsx);
/// a separate task row is only for a shell whose call is not in the transcript.
export type AcpmuxBackgroundState = {
  state: "running" | AcpmuxBackgroundTask["state"];
  reason?: string;
  /// Exit code its end reported (Codex's; Claude Code's from its summary).
  exitCode?: number;
  endedAt?: number;
};

/// A compaction of the chat's context (acpmux `compaction`). `reason` is a wrapper's
/// ("account_switch": subrouter compacted before moving the chat to another account).
export type AcpmuxCompaction = {
  state: "running" | "completed" | "failed";
  /// Failed because its turn ended while it ran; a later end replaces it.
  inferred?: boolean;
  reason?: string;
  trigger?: "auto" | "manual";
  /// Why it failed, in Claude Code's words ("Prompt is too long").
  error?: string;
  preTokens?: number;
  postTokens?: number;
};

/// acpmux moved the chat to its fallback harness after a usage limit (`failover` record).
export type AcpmuxFailover = { from: string; to: string };

/// acpmux moved the chat to another machine or cmux Cloud (`moved` record, `server/place_set.rs`).
export type AcpmuxMoved = {
  /// Target label (`"Cloud"` or machine name such as `"cosmic-gray"`).
  to: string;
  /// Source host label, when recorded.
  from?: string;
  /// Fresh Cloud VM id when moving to Cloud.
  machine?: string;
  /// Human-readable reason from acpmux (e.g. "Mac went to sleep").
  why?: string;
  /// Previous place mode (`"cloud"`, `"auto"`, or `"machine"`), from `undo.mode`.
  fromMode?: string;
};

/// A session recap (acpmux `recap` record, `hub/away_recap.rs`), shown on return after 5+ minutes away.
/// Never a prompt; the daemon decides when. `key`: chat and record seq, which the dismissal remembers
/// (conversation/recapDismissed.ts).
export type AcpmuxRecap = { key: string; text: string; awayMs?: number };

/// "New since you looked" (conversation/SinceDivider.tsx): drawn after the last record the person
/// saw (acpmux `seenSeq`, `hub/seen.rs`) when turns ended since. The recap for the same return
/// (`since` on its record) draws on it, not on its own row.
export const SINCE_DIVIDER = "sinceDivider";
/// `key`: chat and seq, which Jump to new follows (seqs repeat across chats).
export type AcpmuxSince = {
  key: string;
  seq: number;
  turns: number;
  recap?: AcpmuxRecap;
  /// A manual return to a chat that stayed on screen (direct.ts `attentionChanged`): its line shows
  /// at once over rows already in view, and is read without drawing (conversation/unreadState.ts `noteUnreadSide`).
  inPlace?: true;
};

/// An unprompted agent turn (acpmux `background_turn` records): a finished task or subagent
/// (`task_notification`), a wakeup or /loop tick (`scheduled`), or a hook (`system`). `running` until
/// its ended record; then `quiet` says acpmux judged the reply has nothing new (one short line, no
/// question, no link), and `reason` how it ended (`prompt`: a prompt started a real turn meanwhile).
export type AcpmuxBackgroundTurn = {
  id: string;
  trigger: string;
  running: boolean;
  quiet?: boolean;
  reason?: string;
  /// It has rows of its own, so its line opens to them. A turn that only updates others' rows
  /// (an earlier turn's call, a subagent's work) has none.
  hasRows?: true;
  /// What started it, when known: the ended task and whether it merits a response
  /// (acpmux hub/background_cause.rs). Older logs have none.
  cause?: AcpmuxBackgroundCause;
  /// Its task's end went onto the starting call (`AcpmuxBackgroundReaction`); the transcript draws no line.
  attached?: true;
  /// Its task's end went onto a call and it said something (direct.ts `settleReaction`): its rows
  /// draw as the agent's own turn, at the reply column with a footer of its own, never inside the
  /// call or the subagent row that started it (Leo, 2026-11-08: "the text in this situation isn't
  /// from the subagent?"; 2026-11-09: "your response was weirdly folded into the rende?").
  ownTurn?: true;
  /// Where its task came from, cited on its line (direct.ts `backgroundSource`; Leo, 2026-11-05:
  /// "cite the helper/add atribution ... and display the actual code in the raw").
  source?: AcpmuxBackgroundSource;
};

/// The task a background turn answered: the command as typed, and the helper that ran it when not
/// the chat (a subagent's or workflow agent's shell).
export type AcpmuxBackgroundSource = {
  command?: string;
  description?: string;
  ownerId?: string;
  ownerTitle?: string;
};

/// How much a task's end is worth (Leo, 2026-11-03: "there's like... background tasks
/// worth responding to and not worth responding to"), set by acpmux from one table of task kind and status:
/// `silent` (interim stop, subagent step, stop, monitor tick), `result` (final report, exited command), `failure`.
export type AcpmuxBackgroundWeight = "silent" | "result" | "failure";

/// The task a background turn answered: kind (`subagent`, `subagent_step`, `monitor`, `shell`,
/// `unknown`), notification status, weight, starting tool call (`origin`) and the notification's summary.
export type AcpmuxBackgroundCause = {
  kind: string;
  status: string;
  weight: AcpmuxBackgroundWeight;
  origin?: string;
  summary?: string;
};

/// What a background turn left on its task's starting call: `fresh` for an unseen final result (a small
/// mark at the row's edge until the next prompt). The turn's words are never part of it (direct.ts `settleReaction`).
export type AcpmuxBackgroundReaction = {
  turn: string;
  weight: AcpmuxBackgroundWeight;
  fresh?: true;
  /// The end was interim (acpmux cause status `interim`: Claude Code said the agent "is waiting on its
  /// own background work"). A later end of the same call replaces the reaction.
  interim?: true;
};

/// What a run of background-task notifications counts (conversation/backgroundRuns.ts): quiet task
/// turns and finished shells, stopped shells, scheduled checks, other quiet turns, and the folded
/// rows' ids (Find and links open it for one).
export type AcpmuxBackgroundRun = {
  finished: number;
  stopped: number;
  /// Failed shells: the line names how many.
  failed: number;
  scheduled: number;
  other: number;
  /// Members that are shell ends: a run of only those reads "N background commands".
  commands: number;
  /// Members that are subagent ends (folded as a tool call is), and how they ended when alike:
  /// a run of only those reads "N subagents stopped".
  subagents?: number;
  subagentEnd?: "finished" | "stopped" | "disconnected" | "failed";
  /// Members that are harness-written rows (backgroundRuns.ts `harnessWork`), each folded as a tool
  /// call is: task notifications, messages from other agents (an inbox relay counts its messages),
  /// subagents' "Report from" lines.
  notifications?: number;
  messages?: number;
  reports?: number;
  rows: string[];
};

/// A permission policy (narrower than approve-all) the harness cannot keep (`policy_unenforced`
/// record): OpenCode's own settings decide what it asks (`ownSettings`); another harness has no
/// asking mode (`noAskingMode`).
export type AcpmuxPolicyUnenforced = {
  policy: string;
  why: "ownSettings" | "noAskingMode";
};

/// A message held while this chat's agent pair is paused (`agent_pair_held`).
export type AcpmuxHeldMessage = { promptId: string; text: string };

/// acpmux paused messages between this chat and another agent's (`agent_pair_paused` record,
/// conversation/agentPairs.ts): why, what it holds, what it settled, whether it resumed.
export type AcpmuxAgentPair = {
  peer: string;
  peerName: string;
  /// Back and forth without progress, a repeated message, over the cap within `windowSecs`, or a
  /// held message undeliverable after a resume.
  reason: "alternating" | "repeating" | "cap" | "release_failed";
  count: number;
  windowSecs?: number;
  /// Why a release failed (`release_failed`).
  error?: string;
  /// Messages still held, once each, in hold order; a re-pause takes over what an earlier pause
  /// with the same peer held.
  held: AcpmuxHeldMessage[];
  /// Held messages acpmux delivered (`agent_pair_released`).
  released: number;
  /// Held messages it gave up on (`agent_pair_dropped`).
  dropped: number;
  resumed?: boolean;
};

/// What the agent runs on, from its start line (Claude Code's system/init, acpmux
/// `session_info_update._meta.claude`): the summary keeps the latest; a transcript line
/// (conversation/SessionStartNote.tsx) marks a new model or route. `harness` and `cwd` are the chat's.
export type AcpmuxSessionStart = {
  agent: "claude";
  version: string;
  model?: string;
  harness?: string;
  cwd?: string;
};

/// Where a sent prompt is (plans/cmux-next/composer-delivery-DESIGN.md): `sending` until acpmux
/// records it, `delivered` once recorded, `read` once the agent started, else `failed`.
export type PromptDeliveryState = "sending" | "delivered" | "read" | "failed";
/// The hop a send stopped at: pane could not reach acpmux, acpmux refused or never answered, or the
/// agent's turn failed.
export type PromptDeliveryHop = "connection" | "acpmux" | "agent";
/// How long a sent prompt shows nothing before its pending state (PromptDelivery.tsx): fast sends
/// never show it.
export const PROMPT_PENDING_AFTER_MS = 1000;
export type PromptDelivery = {
  state: PromptDeliveryState;
  promptId: string;
  sessionId: string;
  /// When the pane wrote `session/prompt`, acpmux recorded it, and the agent started on it.
  sentAt: number;
  acceptedAt?: number;
  readAt?: number;
  failedAt?: number;
  /// No answer for a while: the pane checks for missed chat events (stallLog.ts). The row stays
  /// pending until the prompt lands or fails.
  slow?: boolean;
  /// A steer sent into the running turn: the row says it is queued behind that turn, never "Not sent".
  queued?: boolean;
  /// acpmux is starting or reconnecting: the pane holds the prompt until it answers (sendWhenReady.ts).
  /// The row says "Sending when ready".
  waitingForHost?: boolean;
  /// The chat's Cloud machine is paused and this send wakes it (cloudWake.ts): the row says "Waking the
  /// machine…"; the prompt goes once it is back (startingSends.ts `withWakingPrompts`).
  waitingForMachine?: boolean;
  hop?: PromptDeliveryHop;
  /// The refusal's code and acpmux's reason (`trust.pending`), which the card's words and actions follow
  /// (sendFailure.ts). `error` is the refuser's own words, for Details.
  code?: string;
  reason?: string;
  error?: string;
  /// The machine acpmux runs on, when it is not this one.
  connection?: string;
};

/// A prompt waiting for the running turn, with its images, in order (Leo,
/// 2026-10-21: a queued row showed only its text).
export type QueuedPrompt = {
  id: string;
  prompt: string;
  /// Only the queue listing's one-line preview has arrived for this prompt.
  previewOnly?: true;
  next?: boolean;
  sending?: boolean;
  images?: QueuedPromptImage[];
  /// Held by the pane, not acpmux, until the folder is trusted (trustHeld.ts).
  held?: boolean;
  /// A held prompt waiting for the Cloud machine to wake instead (cloudWake.ts).
  waking?: boolean;
  inlineParts?: PromptContentPart[];
  /// Another agent's message waiting here (direct.ts `queuedMessage`): drawn in the transcript as its
  /// received card (conversation/queuedMessages.ts), not a queue row.
  message?: IncomingMessage;
  /// acpmux's inbox notice waiting here (provenance `inbox_notice`, hub/inbox.rs): other agents'
  /// messages, not the person's prompt. Like `message`, drawn as threads in the transcript's waiting
  /// group (conversation/queuedMessages.ts), not a queue row.
  inbox?: InboxNotice;
  /// A teammate's prompt in a shared chat (`person_message` provenance): the row names them, and
  /// only they may change it (acpmux refuses others' edits with `queue.not_author`).
  author?: Participant;
  /// acpmux's ask to resume a failed subagent (subagents/retryState.ts `subagentRetryNotice`): the row
  /// names the subagent, not the prompt text.
  retry?: SubagentRetryNotice;
  /// acpmux's own prompt to the agent, by provenance kind (`surge_digest`, `subagent_retry`,
  /// `auto_resume`, ...; `QueuedPromptSummary.origin` `acpmux`, hub/queue_origin.rs). Not the person's:
  /// drawn apart from steer rows, without their actions (ComposerQueue.tsx `SystemNotes`; Leo, 2026-11-24).
  system?: string;
  /// Another agent's message held by the person's Stop (acpmux `queue_paused`, `reason: "stop"`,
  /// hub/cancel.rs): waits until the person's next turn completes or the queue resumes, as its card
  /// says (conversation/QueuedMessageCard.tsx).
  heldByStop?: true;
  /// A guest's prompt awaiting the owner's Approve or Decline (acpmux `awaitingOwner`,
  /// `_acpmux/queue_approve`); never runs unapproved (conversation/QueuedMessageCard.tsx).
  awaitingOwner?: boolean;
  /// The revision of the text the pane holds (a guest's edit makes a new one), which Approve names;
  /// always from the same record as `prompt`.
  revision?: number;
  /// A newer revision is listed whose full text has not reached the pane: Approve waits.
  updating?: boolean;
  /// The newest revision acpmux listed or recorded, which `updating` waits for.
  listedRevision?: number;
  /// The queued incarnation acpmux names for a held prompt (record or listing `turnId`); Approve
  /// names it with the revision (`_acpmux/queue_approve` requires both).
  turnId?: string;
};
/// A prompt's image as acpmux names it; `_acpmux/attachment {sessionId, id}` reads its bytes.
/// `width`/`height` are its natural size when recorded, so the thumbnail is shaped before loading.
export type PromptImage = {
  id: string;
  /// Stable composer attachment identity preserved across acpmux echo so the <img> node does not remount.
  attachmentId?: string;
  mimeType: string;
  name?: string;
  width?: number;
  height?: number;
  src?: string;
  /// The app it came from (attachments.ts `AttachmentSource`), as acpmux kept it.
  source?: AttachmentSource;
};
/// Ordered ACP content; the daemon validates blockIndex/companionOf. Local attachment identities and
/// video previews survive echo. `placed`: the composer put it in the text (inlinePrompt.ts), so the
/// bubble draws in that order; unplaced prompts have none (UserBubble.tsx).
export type PromptContentPart =
  | { kind: "text"; text: string }
  | (PromptImage & {
      kind: "image";
      persisted?: false;
      attachmentId?: string;
      blockIndex?: number;
      placed?: true;
    })
  | {
      kind: "file" | "document" | "audio" | "pasted";
      placed?: true;
      id?: string;
      attachmentId?: string;
      companionOf?: number;
      name: string;
      mimeType?: string;
      size?: number;
      text?: string;
      pageCount?: number;
      uri?: string;
      video?: VideoInfo;
      /// A video's picture size, kept by acpmux (hub/prompt_images.rs), so its sent tile has a box from the
      /// first frame after reload (conversation/sentVideos.ts).
      width?: number;
      height?: number;
      source?: AttachmentSource;
    };
/// A queued prompt's image: `src` is its data URL when the pane has the bytes, else the row reads it
/// by `id`. acpmux names images by SHA-256 of bytes; until then a just-sent one has the composer's id
/// (`local`), so an edit cannot keep or drop it by id.
export type QueuedPromptImage = PromptImage & { src?: string; local?: boolean };

/// A turn's tokens as Anthropic counts them: `output` apart from the input read (fresh input, cache
/// reads, cache writes), each summed over the turn's calls. The running line sums each call (direct.ts
/// `turnTokenSplit`); a finished turn's comes from its `turn_result`. `context` is what the chat held
/// after the last call; `calls` is how many calls were summed, when acpmux names them (tokenSplit.ts).
export type TurnTokenSplit = {
  output: number;
  input: number;
  cacheRead: number;
  cacheWrite: number;
  context?: number;
  calls?: number;
};

/// One retry of a turn's failed model request (acpmux `turn_retrying`): Claude Code's
/// `system/api_retry` (attempt, maxRetries, error, errorStatus) or Codex's stream error.
export type AcpmuxTurnRetry = {
  attempt?: number;
  maxRetries?: number;
  error?: string;
  errorStatus?: number;
  /// acpmux's failure class (hub/outage.rs): the connection failed, not the model.
  cause?: "dns" | "refused" | "timeout" | "unreachable";
  /// The host that could not be reached, when the harness names one.
  host?: string;
  /// When the harness retries, epoch ms (acpmux adds the harness's delay to its own clock).
  retryAt?: number;
  /// What the live line says (hub/turn_retry.rs `retry_line`): model busy or rate-limited, or unreachable.
  line?: "busy" | "unavailable";
  /// How long retries go on before the live line says so, ms from the first.
  showAfterMs?: number;
};

/// The client row carrying the running turn's retries (direct.ts): kind "typing", so no view draws
/// it; the live line reads it (conversation/turns.ts `withRetry`).
export const TURN_RETRY = "turn-retry";

/// One claim a reply makes vs. its turn's runs (acpmux hub/claim_check.rs): `backed`, the newest
/// matching run exited 0; `failed`, it did not; `none`, no run matched.
export type ClaimCheck = {
  text: string;
  kind: "tests" | "build" | "lint" | "typecheck" | "ran";
  verdict: "backed" | "failed" | "none";
  toolCallId?: string;
  command?: string;
};

/// The chat a fork came from, for the "Forked from" row (direct.ts `forked`): its session and title
/// (conversation/ForkedFromLine.tsx links it).
export type ForkedFrom = { parentId: string; chat: string };
/// One side of a model switch: the harness and, when known, the model it ran.
export type ModelSwitchSide = { harness: string; model?: string };
/// A switch onto another harness's model (a fork onto it: `forked` with `harness` and `fromHarness`).
export type ModelSwitch = { from: ModelSwitchSide; to: ModelSwitchSide };

/// The person's own prompt (here or on another device), not another agent's message, task result or
/// bookkeeping: what prompt recall and the scroll rail keep.
export const sentByPerson = (row: AcpmuxRow) =>
  row.kind === "user" && !row.incoming && !row.received && !row.untyped && row.from === undefined;

export type AcpmuxRow = {
  id: string;
  version: number;
  at: number;
  kind: string;
  /// The row-store group this activity row comes from; closed groups page in when their transcript opens.
  foldId?: number;
  /// The acpmux event a turn summary came from; a fork through that turn ends here.
  seq?: number;
  /// The daemon's stable turn identity. Turn results can replay with a new seq, so transcript rows use
  /// this when available.
  turnId?: string;
  text?: string;
  /// A fork's "Forked from" notice: the chat its name links to (conversation/ForkedFromLine.tsx).
  forkedFrom?: ForkedFrom;
  /// A model switch's line in place of "Forked from": from which model to which
  /// (conversation/ModelSwitchLine.tsx).
  modelSwitch?: ModelSwitch;
  /// A fork's parent harness id (`forked.fromHarness`, else the listed parent's harness), so
  /// copied historical failures above the divider still attribute to it.
  forkFromHarness?: string;
  /// Codex's explicit message phase; absent without phase metadata.
  assistantPhase?: "commentary" | "final_answer";
  /// The text is whole: no more deltas, though the row can stay `streaming` until its turn ends. Codex
  /// stamps the phase a second time on `item/completed` (direct.ts; acpmux
  /// codex_app_server/message_phases.rs); a reply arriving in one chunk with its phase is whole already.
  /// A final answer is parsed only then: a half-written tagged ask parses differently per delta
  /// (turns.ts `answerComplete`).
  textComplete?: boolean;
  /// A reply or summary's real turn start, kept after the live clock clears.
  turnStartedAtMs?: number;
  /// A finished reply's checked claims ("tests pass") from acpmux `claim_checks` (hub/claim_check.rs);
  /// each phrase draws a mark (conversation/ClaimMark.tsx).
  claims?: ClaimCheck[];
  streaming?: boolean;
  pending?: boolean;
  failed?: boolean;
  /// A prompt this pane sent: its delivery state (PromptDelivery).
  delivery?: PromptDelivery;
  items?: AcpmuxActivity[];
  /// A background task row's shell, which ended where the row sits (cx-ncc.84).
  backgroundTask?: AcpmuxBackgroundTask;
  /// A compaction row's compaction, noted where it happened.
  compaction?: AcpmuxCompaction;
  /// A failover row's harnesses.
  failover?: AcpmuxFailover;
  /// A machine / Cloud handoff divider (`moved` record, `conversation/MovedDivider.tsx`).
  moved?: AcpmuxMoved;
  /// A recap row's recap.
  recap?: AcpmuxRecap;
  /// The "New since you looked" row's mark.
  since?: AcpmuxSince;
  /// A plan build row's builds (planBuild/PlanBuildCard.tsx): what a plan approval started.
  planBuild?: PlanBuild;
  /// A memory inbox row's offer (conversation/memoryInbox.ts): facts for the instructions file.
  memory?: MemoryOffer;
  /// A no-prompt preset's approval card (conversation/presetApproval.ts): the preset an agent tried to
  /// start a chat on another machine from, and the person's answer.
  presetApproval?: PresetApproval;
  /// A background turn's line (conversation/backgroundTurns.ts): the turn it stands for.
  background?: AcpmuxBackgroundTurn;
  /// A row a background turn made: that turn's id, so its line can fold it (backgroundTurns.ts).
  inBackground?: string;
  /// A running-turn row already there when the chat opened or reloaded (v1 chat: direct.ts
  /// `noteReadWork`), with how many of its items were (activity rows; 0 otherwise). The running turn
  /// draws it folded from the first frame, as the row store sends an open turn's settled work
  /// (turns.ts `withoutReadWork`).
  readAtOpen?: number;
  /// An agent reply to the person's own prompt (conversation/turns.ts answeringPerson): its text draws
  /// even if only punctuation (visibleMessage.ts).
  answersPerson?: true;
  /// Background-task notifications folded under one line (conversation/backgroundRuns.ts), drawn like a
  /// background turn's line, with counts and the folded rows.
  backgroundRun?: AcpmuxBackgroundRun;
  /// A policy note's policy and why the chat's harness cannot keep it.
  policyUnenforced?: AcpmuxPolicyUnenforced;
  /// A hook run's record (acpmux `hook_run`, conversation/hookRun.ts), drawn at Verbose only.
  hookRun?: HookRun;
  /// An agent pair row's pause (conversation/AgentPairNote.tsx).
  agentPair?: AcpmuxAgentPair;
  /// A session start row's agent, version, model, route and folder.
  sessionStart?: AcpmuxSessionStart;
  /// A suggested tasks card's offers (offer/SuggestedTasks.tsx): one group's, in the agent's order, or
  /// a single ungrouped offer.
  offers?: AcpmuxSessionOffer[];
  /// A prompt acpmux sent with a suggested task's result (offer/SuggestedTasks.tsx).
  received?: AcpmuxOfferResult;
  /// A prompt not from the person: another agent's message or bookkeeping (conversation/incomingMessage.ts).
  incoming?: Extract<IncomingPrompt, { kind: "message" | "notice" | "inbox" | "hidden" }>;
  /// The prompt as the agent got it, when the row shows something else (an incoming message's body):
  /// what Retry resends.
  resend?: string;
  /// Another agent's message waiting in the queue (conversation/queuedMessages.ts): the queue entry's
  /// promptId (its ⋯ menu steers, edits, deletes), and whether it was already sent (acpmux marks it
  /// `next`; runs right after the turn).
  /// `lead`: first queued message, explains a Stop hold. `heldByStop`: the person's Stop holds it.
  /// A guest's waiting prompt names them (`person`): `held` until the owner's Approve, `declined` once
  /// declined (one quiet line, never removed silently). `revision` is what this row draws and Approve
  /// names (a later guest edit makes acpmux answer `queue.stale`).
  queuedMessage?: {
    promptId: string;
    next?: boolean;
    lead?: boolean;
    heldByStop?: boolean;
    person?: Participant;
    held?: boolean;
    declined?: boolean;
    revision?: number;
    /// A newer revision is coming: the card says so and offers no Approve until it shows.
    updating?: boolean;
  };
  /// A flattened inbox delivery from a queued message. Keep the source queue target apart from
  /// `queuedMessage` so one wrapper prompt is not every delivery's identity.
  inboxQueue?: {
    promptId: string;
    next?: boolean;
    lead?: boolean;
    heldByStop?: boolean;
  };
  /// A prompt the person did not type (task result, agent message, bookkeeping), drawn as one or not:
  /// prompt recall skips it (composer/promptHistory.ts).
  untyped?: boolean;
  /// A started sessions row's chats, oldest first (started/StartedSessionCard.tsx).
  started?: StartedSession[];
  /// A finished turn's task-line sub-sessions, in start order (conversation/TaskLine.tsx).
  tasks?: StartedTask[];
  toolCount?: number;
  durationMs?: number;
  /// When a footer's `durationMs` ended, if not its own `at`: a stretch the person came in on
  /// (turns.ts `supersededFooters`) worked until their steer. Its Timeline
  /// (conversation/waterfallSpans.ts `waterfall`) starts at this less `durationMs`.
  workEndedAt?: number;
  /// A turn summary's tokens, when the harness reported them on `turn_result` (Claude Code: its main
  /// loop's, acpmux hub/turn_usage.rs).
  tokens?: TurnTokenSplit;
  /// A turn summary's checkpoints, when acpmux recorded them (changes/turnCheckpointSource.ts).
  checkpoint?: SummaryCheckpoint;
  /// A sent prompt's images, as named in acpmux's user_message (hub/prompt_images.rs).
  images?: PromptImage[];
  inlineParts?: PromptContentPart[];
  /// A sent prompt's pasted blocks (`user_message.pasted`, UTF-16 ranges into `text`), each a chip that
  /// opens in place (conversation/promptCollapse.ts).
  pasted?: PasteRange[];
  /// Who sent a prompt the reader did not type: `chief` for the Chief's task, tell, steer or restart
  /// to a subagent (`user_message` promptId `optchat-<kind>:…`).
  from?: "chief";
  /// The sender of a prompt in a shared chat (multiplayer/participants.ts `promptAuthor`); unset for
  /// the owner's own.
  author?: Participant;
  /// The person who answered a `permissionRecord` row's ask (`answeredBy`).
  answeredBy?: Participant;
  /// The machine the person's `acpmux send` ran on (recorded on the client, e.g.
  /// `acpmux-cli#…@big-red`): "via CLI on big-red" under the prompt.
  viaCli?: string;
  /// The harness or app a prompt was sent from via `acpmux send` (`sender_claim` record,
  /// conversation/sentFromHarness.ts): a sender chip, never naming who sent it.
  sentFrom?: SentFrom;
  /// Part of the typed text reads as another agent's output (acpmux `agentText`, a paste from a client
  /// that marks none): the agent it names, if any. One quiet line under the prompt.
  agentText?: { from?: string };
  /// The originating prompt row, so Retry can restore image/PDF attachments.
  retryRowId?: string;
  /// A turn summary of the chat's last turn, which a failed turn's Retry asks acpmux to retry (turns.ts),
  /// even if its prompt was an undrawn acpmux attempt.
  retryable?: boolean;
  /// A turn summary whose footer offers Retry with `prompt` (turns.ts retryTargetAt): the last turn, or
  /// the last prompt-opened one when only notices and reminders follow.
  retryTarget?: true;
  /// The turn's completed edit diff proves it changed files; Retry's tooltip uses this. Missing or
  /// incomplete checkpoint data stays neutral (conversation/turns.ts).
  changedFiles?: true;
  /// A turn footer's answer row (turns.ts), whose right-click menu the footer's More opens.
  answerId?: string;
  /// A footer's whole turn for Copy (conversation/turnCopy.ts): replies and the tool-call runs between
  /// them, in order; undefined when the agent said nothing.
  turnCopy?: TurnCopyPart[];
  /// A finished footer's timed tool calls and thoughts, in order, for its waterfall
  /// (conversation/waterfallSpans.ts `turnWork`, TurnWaterfall.tsx); undefined when none was timed.
  turnWork?: AcpmuxActivity[];
  /// Model calls that ended on this row, as timed by acpmux (claude_stdio/model_calls.rs); the turn's
  /// footer draws each on its Timeline (conversation/waterfallSpans.ts `turnWork`).
  modelCalls?: AcpmuxModelCall[];
  /// The last turn's GitHub call that found no GitHub connection (conversation/githubConnect.ts): its
  /// footer draws the Connect GitHub card.
  githubConnect?: GitHubConnectNeed;
  /// A footer added by turns.ts `supersededFooters` where the person came in mid-turn (a steer, or a
  /// new prompt over a turn with no summary): the stretch counts as ended, and the footer offers Copy.
  superseded?: boolean;
  retryAttachments?: ComposerAttachment[];
  status?: string;
  error?: string;
  /// acpmux's typed reason for a failed turn (`errorCode`), for its card (failureCopy.ts).
  errorCode?: string;
  /// Harness profile id that ran this turn (`turn_result.harness`, or inferred before a fork or failover).
  harness?: string;
  permission?: AcpmuxPermission;
  /// A `questionRecord` row's question, answered or cancelled (question/record.ts).
  question?: AgentQuestion;
  /// A `nextStep` row's tagged ask and, once a later prompt picked one, that answer
  /// (conversation/nextStepAsk.ts, NextStepCard.tsx). `superseded`: a later turn ended on its own card,
  /// so this folds; `answer` then holds what the person said after it, if anything.
  nextStep?: { ask: NextStepAsk; answer?: string; superseded?: boolean };
  /// A `walkthrough` row's browser walkthrough (conversation/walkthroughModel.ts, Walkthrough.tsx).
  walkthrough?: Walkthrough;
  /// A `permissionRecord` row's answer, its ask in `permission` (permissions/record.ts).
  decision?: PermissionDecision;
  /// A turn summary whose turn draws a "Worked for" line (conversation/turns.ts), so the footer skips
  /// the time and count.
  folded?: boolean;
  /// A Worked-for row's actual open state, including a provisional key from paged history.
  foldOpen?: boolean;
  /// A running turn's header whose fold has nothing to open yet (turns.ts `liveFoldHidesWork`): the
  /// first call still runs on the live line, or no step came. No chevron until work lands.
  foldEmpty?: boolean;
  /// A turn's header ("Worked for", turns.ts `turnHeaderId`) is one row for the whole turn: `running`
  /// while it runs ("Working for 32s", clock ticking from `at`, held at `durationMs` once the answer
  /// came), unset once it ended.
  turnPhase?: "running";
  /// Work shown inside an open "Worked for": its turn has ended.
  settled?: boolean;
  /// A reply to the person (not a short note) inside an open "Worked for": settled, yet keeps its own
  /// action row (hasReplyActions; conversation/turns.ts shapeTurn).
  foldedReply?: boolean;
  /// A run of finished tool calls folded under one summary line (conversation/turns.ts `codexRuns`,
  /// conversation/toolRunSummary.ts). False keeps a run awaiting edit permission uncollapsed.
  foldRun?: boolean;
  /// A folded run inside the open "Worked for" of a steered turn: starts open, so opening Worked for
  /// shows all work (conversation/turns.ts, turnFoldSteered.experiment.ts).
  runOpen?: true;
  /// A "Worked for" line naming the work it holds (turnFoldSteered `header` arm).
  workedRuns?: AcpmuxActivity[];
  /// Calls a "Worked for" hides, counted by its line with Fold Summary Counts on
  /// (conversation/turns.ts `workedCountsText`, `FOLD_COUNTS_SWITCH`).
  foldCalls?: AcpmuxActivity[];
  /// A run of one-line agent-to-agent message rows folded under one line (conversation/messageRuns.ts).
  messageRun?: AcpmuxMessageRun;
  /// Transcript frame the row draws in when not its id: a message run's line takes its first row's
  /// frame (conversation/messageRuns.ts), so folding keeps the same element, not unmount and re-enter.
  /// React key and live entrance follow it (`rowFrameKey`); fold set, Find, selection key by id.
  frame?: string;
  /// The live turn's latest row, whose last thought may still stream (conversation/turns.ts).
  live?: boolean;
  /// An ended turn's row drawn as its live turn drew it until it is off screen
  /// (conversation/turnEndKeep.ts, thoughts.ts `withTurnEndKept`): a thought row keeps its last
  /// thought, and a footer that would be empty (turns.ts isEmptyFooter) keeps the live line's slot.
  turnEndKept?: true;
  /// A running turn's status line: the title of the call in flight (WorkingFor.tsx).
  doing?: string;
  /// Status line before the turn's first output: "Thinking" beside the turn's time (WorkingFor.tsx).
  thinkingNow?: boolean;
  /// The harness is retrying a failed model request (acpmux `turn_retrying`, hub/turn_retry.rs): on the
  /// `TURN_RETRY` row, and on the live line, which says the model cannot be reached instead of
  /// "Thinking" (conversation/Thinking.tsx).
  retry?: AcpmuxTurnRetry;
  /// When the retries began, on this computer's clock, so "Can't reach the model" waits out the shared
  /// bound from then, not from when the line was drawn.
  retryAt?: number;
  /// On the `TURN_RETRY` row: how long the finished retries took, which the live line's "Thinking"
  /// time leaves out (conversation/turns.ts `withRetry`).
  retriedMs?: number;
  /// A running turn's status line as the turn's last row (conversation/turns.ts): no rule under it,
  /// and its clock never stops while the turn runs.
  below?: boolean;
  /// Codex-style live line (conversation/turns.ts `codexLiveTurn`, Thinking.tsx): start of the call in
  /// flight on this computer's clock; whether `doing` is a raw command ("Running <command>", or
  /// "Running a command" if empty); `doingDraft`: shell call with no command yet ("Writing a command");
  /// `untimed`: no time beside "Thinking" (older layout, where "Working for" timed the turn); and the
  /// streaming text it waits behind, by id and version, while it moves.
  doingAt?: number;
  doingShell?: boolean;
  /// acpmux tool kind of the call the live line names (`execute`, `read`, ...): the thinking glyph
  /// plays its trigger (conversation/thinkingGlyphModel.ts `glyphTrigger`).
  doingKind?: string;
  /// Call id of a command still running in an earlier run that draws no row for it (conversation/turns.ts
  /// `lineCall`, `codexRuns`). While the reader is scrolled up, it stays out of its run once the line
  /// lets go (conversation/turnEndHold.ts `callsToHold`).
  linedCall?: string;
  /// `doing` names the latest step, finished, held until the next step (conversation/turns.ts
  /// `liftedStep`): "Ran grep …".
  doingDone?: boolean;
  /// Id of the call `doing` names, running or just finished (conversation/turns.ts `codexLiveTurn`):
  /// while it stays the same, the line's words change in place with no roll.
  doingCall?: string;
  /// How long that finished step took, own start to end (conversation/turns.ts `liftedStep`); the live
  /// line shows it beside the step, never the turn's time.
  doingForMs?: number;
  /// What the Codex-style live line says when it names no call (conversation/turns.ts `codexLiveTurn`):
  /// waiting on foreground subagents (`liveAgents` still running), writing the reply, or compacting
  /// (`liveCompaction` running, timed from `doingAt`, or just completed). None read "Thinking"
  /// (Leo, 2026-11-03: "i think the "thinking" accounting is also off pretty frequently"); the
  /// compaction row folds into the line (Leo, 2026-11-07: "You're not thinking during this time ...
  /// That should replace the thinking area").
  liveState?: "subagents" | "writing" | "compacting";
  liveAgents?: number;
  /// Names of the foreground subagents the line waits on, as the tray shows them (conversation/turns.ts
  /// `foregroundAgentNames`): "Waiting on subagent Explore auth", never only a count.
  liveAgentNames?: readonly string[];
  liveCompaction?: AcpmuxCompaction;
  /// With the line reading "Thinking" past the first step (conversation/turns.ts `liveClock`, this
  /// computer's clock): when this stretch began (the time ticks from it), and when the turn last heard
  /// anything; SILENT_MS of silence reads "Waiting". `heardKey` changes with every event the turn's
  /// rows take (Thinking.tsx `useChangedAt`).
  phaseAt?: number;
  heardAt?: number;
  heardKey?: string;
  /// What a silent line waits on, so it never reads a bare "Waiting" (conversation/liveWait.ts): the
  /// model reading a returned call, its first reply, another agent's message, a queued message, or its
  /// next step.
  liveWait?: LiveWait;
  /// With the line reading "Waiting on N subagents" (conversation/turns.ts, this computer's clock): when
  /// the wait began (the turn's rows last did anything), so the time shown is the wait's, not the turn's.
  waitAt?: number;
  /// The live line's clock is the turn's whole time, past its first step: "4m", or "2s · 4m" after a
  /// step's own time, so it never reads as the named step's time (conversation/Thinking.tsx).
  turnTotal?: boolean;
  /// The call in flight messages another agent (conversation/turns.ts `sendingTo`: shell `acpmux send`,
  /// sub-session `send_message`): the line reads "Sending message to <doingSendTo>", and
  /// `doingSendSession` is the sub-session, shown by name once the list has it.
  doingSendTo?: string;
  doingSendSession?: string;
  doingDraft?: boolean;
  untimed?: boolean;
  /// Live line under a running turn's "Working for" header (turns.ts `shapeLiveTurn`, `sentHeader`):
  /// the header already says what the chat waits on, so the line does not repeat it.
  headed?: boolean;
  /// The live line's turn, by its prompt's row id (conversation/thinkingVerbs.ts): kept from send to
  /// echo, so the verb stays one word for the whole turn.
  verbKey?: string;
  quietKey?: string;
  /// When the reply `quietKey` names was written, on this page's clock (conversation/turns.ts).
  quietAt?: number;
  /// The call in flight is a command: the line offers "⌃B to run in background" (BackgroundHint.tsx;
  /// never on the command's own row) and leads with the terminal glyph (WorkingFor.tsx).
  doingCommand?: boolean;
  /// Disclosure of the group drawing the call's own row, and whether it opens by default: while open
  /// the row names the call, so the line does not (conversation/turns.ts `ownRow`).
  doingGroup?: string;
  doingGroupOpen?: boolean;
  /// The run line replacing `doingGroup` when the run folds (TurnRows.tsx `runLinks`), none for an edits
  /// group: the group reads open or closed with it (WorkingFor.tsx).
  doingRun?: string;
  /// A "Worked for" fold mixing the agent's messages with work reads "N previous messages", as Codex's
  /// does (conversation/turns.ts `foldMixesMessages`).
  previous?: number;
  /// Agent-to-agent messages a finished turn's "Worked for" folds, named in the `messages` arm of
  /// workedForMessages.experiment.ts (conversation/turns.ts `shapeTurn`).
  workedMessages?: { sent: number; received: number };
  /// A finished turn drawing only its closed "Worked for" (a wake that only ran tools), joined with the
  /// bare turns after it into one line (conversation/turns.ts `joinBareWorked`): each member's fold key.
  /// Opened, each draws its own line; `head` names the first's, and a click on any closes all (`foldCovers`).
  workedRun?: { ids: readonly string[]; head?: string };
  /// A finished turn's "Worked for" line: every call the turn made, after its time (turnFoldStyle.ts
  /// `countsCalls`).
  workedCalls?: number;
  /// A finished turn's "Worked for" that said nothing to the person: tool rows only, no reply
  /// (conversation/turns.ts `said`). Closed, its line draws no rule (conversation.css `[data-alone]`).
  workedAlone?: true;
  /// The prompt of other agents' messages a finished turn's "Worked for" folds (conversation/turns.ts
  /// `shapedTurn`): the line stands for it where the closed fold draws none, keeping the turn's minimap
  /// tick (threadMinimap/model.ts `minimapTurns`).
  foldedPrompt?: AcpmuxRow;
  /// A prompt queued behind a harness switch (its id there), which offers Cancel (harnessSwitch.ts).
  queued?: string;
  /// A prompt sent into a running turn: `waiting` until the agent reads it (when its current step ends),
  /// then `landed`.
  steer?: "waiting" | "landed";
  /// The steer came while the reply streamed, and acpmux never said the agent read it (`steer_read`,
  /// direct.ts `landSteer`): the reply held open over it is the one it came into, so an ended turn draws
  /// the bubble over the whole reply (turns.ts `lateSteersLast`).
  steerOverReply?: true;
  /// A prompt sent now that ended its turn (acpmux cancels, or the agent `end_turn`s) and runs next:
  /// accepted, drawn inside that turn (turnStart.ts ``continuesTurn``), with no mark of its own.
  continues?: boolean;
  /// A hidden prompt row opening the turn acpmux carried the person's unread steer into: that steer's
  /// row id, which keeps its place in the turn before (direct.ts `openCarriedTurn`).
  carries?: string;
  /// Summary of a turn ended by a prompt sent now, not Stop or Esc (direct.ts): the turn goes on under
  /// that prompt, so it draws no "You stopped after" (conversation/turns.ts).
  continued?: boolean;
  /// A stopped turn's summary that acpmux ended itself since the agent never answered Stop
  /// (`cancelForced`, hub/cancel.rs). Draws as any stop; only the footer's tooltip says so.
  stopForced?: true;
  /// What stopped the turn, as acpmux's `turn_result` names it (`stopCause`, hub/stop_cause.rs):
  /// `person` (the person's Stop or Esc), `requested` (another agent or client), `message` (its agent
  /// was interrupted to read a message and went on in the next turn), `moved`, `quit`, `restart`,
  /// `agent` (its harness ended it). The fold says "You stopped after" only for `person`
  /// (conversation/turns.ts `turnTimeKey`).
  stopCause?: string;
  /// A steer logged after its turn's Stop and never read: drawn as a plain message below the stop
  /// (direct.ts `deferLateSteers`) until acpmux runs it as the next prompt.
  afterStop?: true;
  /// A waiting steer's promptId, which its Send now names (conversation/PendingSteer.tsx).
  steerPromptId?: string;
  /// A prompt's promptId as acpmux recorded it (its `user_message` record's): the thread rail keys its
  /// tick on it, same live, after the echo, and on history reload.
  promptId?: string;
  /// The last turn's footer carries its prompt, for Retry (conversation/turns.ts).
  prompt?: string;
  /// A failed turn that retried an earlier failed one (prompt `P~resume-n`): its card says it failed
  /// again, so a Retry failing as fast as the first (a gateway outage) is not read as a dead click
  /// (cmux#34369).
  failedAgain?: true;
  /// A failed turn the chat went on past (conversation/turns.ts `markRecovered`): a later turn finished,
  /// or the agent answered in one (Continue, acpmux's continuation, fork, new message), so its error
  /// card or capacity wait no longer draws (cmux#48434; Lawrence, 2026-12-07).
  recovered?: true;
  /// The latest stopped turn with no successor: the empty composer can offer Resume. Eligibility
  /// metadata only; no footer control or height.
  resumable?: boolean;
  /// The last turn's footer when it failed after doing work, or with no prompt to resend (a notice
  /// started it): its error card leads with Continue, which resumes with context, instead of Retry
  /// (conversation/errorRecovery.ts).
  continuable?: boolean;
  /// An edited-files card of an ended turn, which offers Undo (conversation/turns.ts).
  ended?: boolean;
  /// Final drawn row of a latest turn with no turnSummary: keeps the turn gap of a footer without a
  /// permanent runway under every turn (conversation/turns.ts).
  lastTurn?: boolean;
  /// Row ids of the edits an edited-files card merges, so Find reaches each (chatFind.ts).
  merged?: string[];
  /// Rows a run absorbed (conversation/turns.ts `mergeShortNotes`): its own, the short note and the run
  /// after it, so Find and a shell's count reach each (chatFind.ts).
  joined?: string[];
  /// A closed fold's line drawing only a step's calls, not its edits (conversation/turns.ts `lineWork`):
  /// not that step's open-fold copy, so a Find match in the step opens the fold (chatFind.ts isFindRow).
  partial?: boolean;
  /// Messages other sessions sent that the agent has not read, drawn as one group, each once, oldest
  /// first (conversation/pendingMessages.ts, PendingMessagesCard.tsx).
  pendingMessages?: {
    rows: readonly AcpmuxRow[];
    displayRows?: readonly AcpmuxRow[];
    flat?: boolean;
  };
  /// A received row expanded from an inbox notice; keeps its waiting run flat.
  inboxDelivery?: true;
  /// The inbox notice row a delivery was expanded from (laneNoticeBatches.ts `inboxChildren`): its turn
  /// keeps the notice's fold key and minimap anchor (turns.ts `turnFoldFor`, threadMinimap/model.ts `minimapTurns`).
  inboxSource?: string;
  inboxDeliveryBatch?: true;
  /// Kept for a preview-only inbox delivery so opening it can hydrate its thread.
  inboxThread?: {
    threadId: string;
    label?: string;
    sender: string;
    preview: string;
    /// The newest message whole, when acpmux sent it (inboxNotice.ts `newest`).
    newest?: string;
    count: number;
    promptIds: readonly string[];
    fromSession?: string;
    fromHarness?: string;
    /// acpmux could not verify its sender (conversation/senderIdentity.ts).
    unverified?: true;
    /// Sender as acpmux recorded it (inboxNotice.ts `SenderRef`): the chip opens that chat by it, not by the bare name shown.
    senderRecord?: { session?: string; label?: string };
  };
  laneNoticeBatch?: {
    kind: "report" | "inbox";
    rows: readonly AcpmuxRow[];
    verdicts: Partial<Record<"SHIP" | "BLOCK" | "FIX" | "HOLD", number>>;
    threads: readonly { id: string; sender: string }[];
  };
  /// A shell mode command's block (shell/shellRuns.ts); added by the page, never from acpmux.
  shell?: ShellRun;
  /// A subagent group's subagents (subagents/subagentFold.ts).
  subagents?: Subagent[];
  /// Start line: how many of its `subagents` it names; it counts the rest (runningTray.ts `startedLineModel`).
  startedNamed?: number;
  /// Start line: every named subagent ended, none failed (runningTray.ts `startedLine`).
  startedAllEnded?: true;
  /// Start line beside a closed "Worked for" that hides its done lines: reads "{name} finished"
  /// (turns.ts `outside`; SubagentStartedLine.tsx).
  startedEndedLine?: true;
  /// Background turn line: the subagent whose report started the turn (subagents/runningTray.ts
  /// `withSubagentLines`; BackgroundTurnLine.tsx).
  subagentReport?: Subagent;
  /// The report is the subagent's first, drawn under its "Subagent finished" line.
  subagentReportFirst?: true;
};

/// One model call as acpmux timed it from the call's stream (claude_stdio/model_calls.rs,
/// `_meta.acpmux.timing` on `usage_update`), unix ms on the daemon's clock: request out, first byte, last token.
export type AcpmuxModelCall = {
  requestAt?: number;
  firstTokenAt: number;
  lastTokenAt: number;
  /// The call streamed thinking.
  thought?: true;
};

export type AcpmuxActivity = {
  kind: string;
  text: string;
  status?: string;
  /// A thought's first and latest chunk (epoch ms) for "Thought for 12s" (ThoughtRow.tsx `thoughtDuration`).
  /// For a Timeline model call (kind `model`, waterfallSpans.ts `turnWork`): request to last token.
  startedAt?: number;
  endedAt?: number;
  /// A Timeline model call's first byte (epoch ms), for its hover's wait.
  firstTokenAt?: number;
  /// A Timeline model call that thought.
  thought?: true;
  tool?: {
    id: string;
    title: string;
    kind?: string;
    status: string;
    /// A result whose call is on an older page and that shows nothing alone: kept so paging can join it
    /// to its call, uncounted until then (hiddenTools.ts `isCompletedPlumbingTool`).
    awaitingCall?: true;
    inputSummary?: string;
    output?: string;
    /// Output starts after the call's beginning: its oldest lines went with shed records (direct.ts
    /// `shedOlderHeld`) and scrolling up reads them back (`foldOlder`). The Shell block marks the cut like a read tail.
    earlierOutput?: true;
    /// A shell call's command line (`rawInput.command`), for its Shell block.
    command?: string;
    /// The call's short self-description (Claude Code Bash `rawInput.description`): command rows show it
    /// instead of the raw command, which the Shell block still shows.
    description?: string;
    /// A finished shell call's exit status (Codex `rawOutput.exit_code`).
    exitCode?: number;
    /// Start and end (epoch ms, end once completed or failed), for a command row's duration.
    startedAt?: number;
    endedAt?: number;
    diffs?: AcpmuxFileDiff[];
    locations?: AcpmuxLocation[];
    /// The input's file (`rawInput.file_path`) and canonical path (`_meta.acpmux.canonicalPath`), when recorded.
    inputPath?: { path: string; canonical: string };
    /// Images the call returned (ACP `image` blocks), as data URLs.
    images?: string[];
    /// A shell that went to the background: running, then how it ended.
    background?: AcpmuxBackgroundState;
    /// The agent's reaction to its background task ending (`AcpmuxBackgroundReaction`).
    reaction?: AcpmuxBackgroundReaction;
    /// The person approved the permission ask (Allow, Always allow, or a switch to the highest mode
    /// while the card was open): the row says "Approved" instead of a receipt line (direct.ts `markApproved`).
    approved?: true;
    /// Harness metadata naming a built-in tool; titles are labels and cannot identify plumbing calls like ToolSearch.
    provenance?: { claudeTool?: string; claudeCodeToolName?: string };
    /// The subagent a SendMessage goes to, as the daemon names it (`_meta.acpmux.recipient`, subagents.rs
    /// `recipient`): the "Sent to" row uses it when the page has no row of that subagent's Agent call.
    recipient?: string;
    /// A test command's results so far, as acpmux counts them from its output while it runs
    /// (`_meta.acpmux.testResults`, acpmux hub/tool_test_results.rs): the ticking pass/fail panel under
    /// its command row (conversation/TestResultsPanel.tsx).
    testResults?: AcpmuxTestResults;
  };
};

/// A test run's counts and failures (acpmux hub/tool_test_results.rs `to_json`).
export type AcpmuxTestResults = {
  runner: string;
  passed: number;
  failed: number;
  skipped: number;
  /// The call ended: these are its final counts.
  done: boolean;
  failures: { name: string; path?: string; line?: number; message?: string }[];
  /// Failures past the 50 kept.
  moreFailures?: number;
};

/// A file change from an ACP `diff` content; `oldText` is absent for a new file. `line`: where it
/// starts, if locations name it. `fragment`: texts are part of the file (`_meta.acpmux.fragment`, a reopened Codex
/// hunk). `fromInput`: read from the call's input (direct.ts `inputDiffs`). `canonical`: the file's one
/// spelling (`_meta.acpmux.canonicalPath`).
export type AcpmuxFileDiff = {
  path: string;
  oldText?: string;
  newText: string;
  line?: number;
  fragment?: true;
  fromInput?: true;
  canonical?: string;
};

/// A file a tool call names (ACP `locations`), with a canonical path as in `AcpmuxFileDiff`.
export type AcpmuxLocation = {
  path: string;
  line?: number;
  canonical?: string;
};

/// Identity of a tool call path: acpmux's canonical path (absolute; links, `.`, `..` and volume case
/// resolved, so `./notes.txt` and `Notes.txt` on a case-insensitive volume match; in a repo the turn
/// checkpoint's `${root}/${path}`). Without one (older log or peer) it is `path`. Rows, diffs and Undo use `path`.
export const pathKey = (file: { path: string; canonical?: string }) => file.canonical ?? file.path;

/// The canonical path this tool call recorded for `path` on a diff, location or its input.
export function toolCanonical(tool: NonNullable<AcpmuxActivity["tool"]>, path: string): string | undefined {
  const named = (file: { path: string; canonical?: string }) => file.path === path && file.canonical !== undefined;
  return (
    tool.diffs?.find(named)?.canonical ??
    tool.locations?.find(named)?.canonical ??
    (tool.inputPath?.path === path ? tool.inputPath.canonical : undefined)
  );
}

/// A Write with unknown old contents: whole new text, no old text, still a fragment because the result
/// confirmed neither a create nor the old text (acpmux claude_stdio `settle_write`: overwrite without
/// `originalFile`, oversized, no result, cut-off adopted Write). Its lines aren't added lines, so turn files
/// omit it (diff.ts `turnFiles`) and the edited-files card lists it without counts (`plainEditLabels`).
/// A Write from input is known: `inputDiffs` builds one only when the result said created.
export const contentsUnknown = (diff: AcpmuxFileDiff) =>
  diff.oldText == null && diff.fragment === true && diff.fromInput !== true;

/// An agent's ask for a secret (cx-ncc.42, acpmux `hub/secrets.rs`): the `secret_request` record holds
/// only name and reason, never a value. The card answers with `_acpmux/secret_submit`.
export type AcpmuxSecretAsk = {
  secretId: string;
  name: string;
  reason: string;
  /// A sudo card (acpmux `hub/elevation.rs`, `elevation_request`): exact argv, machine, time limit.
  /// Answered by the same `secret_submit`, with the password.
  elevation?: { argv: string[]; host: string; timeoutSecs?: number };
};

/// An agent's offer of a parallel chat (cx-807da, acpmux `hub/offers.rs`): the `session_offer` record,
/// and `session_offer_decision` once answered. Title and prompt are agent text, drawn as plain text.
export type AcpmuxSessionOffer = {
  offerId: string;
  title: string;
  prompt: string;
  cwd: string;
  worktree: boolean;
  harness?: string;
  model?: string;
  /// Offers suggested together (`suggest_tasks`) share one and draw as one card.
  groupId?: string;
  /// `here`: the person had this chat do it; its prompt went to this chat.
  outcome?: "accepted" | "dismissed" | "here";
  childSessionId?: string;
  /// A started offer's chat while watched: its status (acpmux session list) and latest tool call title.
  childStatus?: string;
  activity?: string;
};

/// The `_meta.provenance` on the prompt that returns a started offer's result to the offering chat (cx-lo9yf).
export type AcpmuxOfferResult = {
  offerId: string;
  childSessionId: string;
  title: string;
};

/** The app, resource, or working directory an approval covers. */
export type AcpmuxPermissionScope = {
  kind: "app" | "resource" | "directory";
  value: string;
};

/** A daemon-owned OS access block. Approving retries one retained operation, never grants OS rights. */
export type ExternalAccess = {
  kind: "files_and_folders" | "full_disk_access";
  target: string;
  operation: "read_text_file";
  platform: "macos";
};

export type AcpmuxPermission = {
  externalAccess?: ExternalAccess;
  permissionId: string;
  groupId?: string;
  turnId?: string;
  title?: string;
  command?: string;
  description?: string;
  rule?: string;
  /** The target of ACP v2's permission subject, if given. */
  scope?: AcpmuxPermissionScope;
  kind?: string;
  /// The tool call it asks about: a subagent's own call when one asks (summary/SubagentStatusList.tsx).
  toolCallId?: string;
  /// Changes proposed by this ask only; not yet applied to the workspace.
  diffs?: AcpmuxFileDiff[];
  /// The Markdown plan a plan approval asks about (Claude Code ExitPlanMode, Grok `x.ai/exit_plan_mode`,
  /// Cursor `create_plan`; direct.ts `permissionPlan`).
  plan?: string;
  /// Whether the person may edit the plan first: Claude Code's ExitPlanMode, whose allow carries the
  /// edited plan back (`_acpmux/plan/build` `plan`).
  planEditable?: boolean;
  pending: boolean;
  options: {
    id: string;
    name: string;
    allow: boolean;
    kind?: string;
    description?: string;
    rule?: string;
  }[];
  /// The question asked (AskUserQuestion, Codex user input, interactive ACP ask, the Chief), mapped by
  /// question/model.ts; unset for a tool permission.
  question?: AgentQuestion;
};

/** A model acpmux probed or a profile declared (`_acpmux/models`); declared entries may carry catalog
 *  metadata, ranked between the cmux catalog and user overrides. */
export type AcpmuxCatalogModel = {
  id: string;
  name?: string;
  isDefault?: boolean;
  /** Daemon catalog metadata is not proof the account reported this model. */
  curated?: boolean;
  declared?: boolean;
  unavailable?: string;
  codexUpdateVersion?: string;
  shortName?: string;
  family?: string;
  efforts?: string[];
  /** Set when the catalog/profile explicitly supplied the effort capability, including []. */
  effortsDeclared?: boolean;
  defaultEffort?: string;
  fast?: boolean;
  inlineFast?: boolean;
  serviceTiers?: (string | { id: string; name?: string; description?: string })[];
  contextWindow?: number;
  /** The catalog release an alias stands for (picker catalog alias rows). */
  release?: string;
  /** The Cloud plan's included model (cloudV2Inference.ts): this note beside its name, and its row leads the list. */
  included?: string;
  /** That note in full, its tooltip ("Included with your plan · zero data retention"). */
  includedTitle?: string;
};

/// A change to a waiting prompt (`_acpmux/queue_edit`): text, place (0 runs next), send now (steered into
/// the running turn when its agent steers), or `interrupt`: stop the running turn and run it next.
export type QueueEdit =
  /** New text; images kept, or with `images` (acpmux ids) only those. */
  | { op: "update"; text: string; images?: string[] }
  | { op: "move"; index: number }
  | { op: "send_now" }
  /** The queue row's Steer: `send_now`, except that an agent that cannot steer stops its turn and runs it next. */
  | { op: "steer" }
  | { op: "interrupt" }
  /** Runs a queue a failed turn paused; any of its prompts names it. */
  | { op: "resume" }
  /** Takes back a steer the agent has not read yet (the X beside it); false once it was read. */
  | { op: "withdraw" };

/** Source of a chat's running limit: its override, an ancestor's, the workspace's, settings
 *  (`agents.subsessions.maxRunning`) or acpmux's default. */
export type SubsessionLimitSource = "session" | "inherited" | "workspace" | "settings" | "default";

/** How many sub-sessions of a chat run a turn at once (acpmux `subsessionLimits.maxRunning`, 1 to 1000),
 *  plus acpmux's count of those running and waiting for a slot when read. */
export type SubsessionLimits = {
  maxRunning: number;
  maxRunningSource?: SubsessionLimitSource;
  running?: number;
  queued?: number;
};

/// Claude Code's /context breakdown as acpmux keeps it (claude_stdio `context_breakdown`).
export type AcpmuxContextBreakdown = {
  /// `id` is Claude Code's (`system_prompt`, `mcp_tools_deferred`, `free_space`, ...) if named; `name` is the display name.
  categories: {
    id?: string;
    name: string;
    tokens: number;
    kind: "used" | "free" | "buffer" | "deferred";
  }[];
  memoryFiles: { path: string; type: string; tokens: number }[];
  mcpTools: { name: string; serverName: string; tokens: number }[];
  /// Only when skills take context.
  skills?: { name: string; tokens: number }[];
  totalTokens: number;
  maxTokens: number;
};

/// A chat's plan usage limits from acpmux (claude_stdio `usage_limits`): `id` is `session` (5 hours),
/// `weekly`, `weekly_opus`, `weekly_sonnet` (Codex: minutes like `60m`, or slot `primary`); `usedPercent` 0-100;
/// `resetsAt` unix seconds, only if the harness said; `windowMins` when Codex named it. `plan` (Codex
/// `planType`) and `credits` (balance or unlimited) only when reported; Claude Code gives neither.
export type AcpmuxUsageLimits = {
  windows: {
    id: string;
    usedPercent: number;
    resetsAt?: number;
    windowMins?: number;
  }[];
  plan?: string;
  credits?: { balance?: string; unlimited?: boolean };
};

/// Optional Labs workflow payload. acpmux doesn't emit it yet; the wire shape gives the future event a
/// typed adapter seam without deriving workflow state from rows.
export type AcpmuxWorkflowWire = {
  id: string;
  title: string;
  state: "pending" | "running" | "paused" | "completed" | "failed";
  phase?: string;
  phases?: {
    id: string;
    name: string;
    state: "pending" | "running" | "completed" | "failed";
    agentIds?: string[];
  }[];
  agents?: {
    id: string;
    name: string;
    state: "pending" | "running" | "waiting" | "completed" | "failed";
    doing?: string;
    tokens?: number;
    transcriptRowId?: string;
  }[];
  elapsedMs?: number;
  tokens?: number;
  large?: boolean;
  selectedAgentId?: string;
};

/** Why a tab's chat is missing: absent from the daemon list at open (`notListedAtOpen`), or it left
 * the list while shown (`leftListWhileShown`). */
export type MissingSessionReason = "notListedAtOpen" | "leftListWhileShown";

/// Whether the pane's acpmux link is up. A snapshot's `connection` names why it was emitted ("connected",
/// "session changed", an event kind, "failed"), not link state: only "disconnected" or "connecting…" is down.
/// Never compare with "connected".
export function linkUp(connection: string): boolean {
  return connection !== "disconnected" && !connection.startsWith("connecting");
}

/** Incremental journal attribution for the Session Info "Where the time went" chart. */
export type AcpmuxTimeCategory = {
  id: string;
  wallMs: number;
  tokens?: number;
};
export type AcpmuxTimeSpan = {
  turnSeq: number;
  turnId?: string;
  category: string;
  startAt: number;
  endAt: number;
  tokens?: number;
  /** Measured usage for the whole turn; phase/category attribution may be missing. */
  turnTokens?: number;
};
export type AcpmuxTimeBreakdown = {
  totalMs: number;
  totalTokens?: number;
  tokensComplete: boolean;
  categories: AcpmuxTimeCategory[];
  spans: AcpmuxTimeSpan[];
};

export type AcpmuxSnapshot = {
  type: "snapshot";
  /// One-shot admission warning of an Auto start: no `sessionId` while `session/new` waits for a machine
  /// being added (`_acpmux/admission_waiting`), then the returned one while the chat starts.
  startupAdmission?: { sessionId?: string; scalingUp: true };
  /** The selected chat's daemon-owned retry, including the last automatic attempt. */
  autoResume?: AutoResumeStatus;
  /** The chat acpmux holds for capacity (hub/capacity_wait.rs): one calm state, never red. */
  capacityWait?: CapacityWaitState;
  protocolVersion: number;
  rows: AcpmuxRow[];
  /// Reply row ids removed by message_superseded events; refresh retention must not restore them.
  supersededRows?: string[];
  /// Each subagent's own rows by subagent id, opened from its group line (subagents/childRows.ts).
  subagentViews?: Record<string, AcpmuxRow[]>;
  /// Agent ids whose usage/progress changed in this snapshot, so rows subscribe without rescanning every agent.
  subagentProgress?: Record<
    string,
    {
      agents?: {
        done: number;
        started: number;
        failed?: number;
        queued?: number;
      };
      tokens?: number;
      toolUses?: number;
    }
  >;
  /// Monotonic structural revision of the subagent list; usage-only updates don't change it.
  subagentStructureVersion?: number;
  sessions: AcpmuxSessionEntry[];
  browserWorkspaces?: BrowserWorkspaces;
  /// Who else has a shared chat open and who types (multiplayer/participants.ts).
  presence?: ChatPresence;
  /// A Fork Conversation acpmux hasn't answered, since when (Unix ms): the line above the composer with
  /// Cancel (ForkPendingLine.tsx). `switching`: a switch onto another harness's model
  /// (`forkTo`), which the line names as a switch, not a fork.
  forkPending?: { since: number; switching?: true };
  /// Present only with an acpmux workflow event; Labs surface hidden otherwise.
  workflow?: AcpmuxWorkflowWire;
  /** Peer names the acpmux daemon advertises, including peers without chats. */
  peers?: string[];
  /// Peer transport: `ssh` for an `ssh://` peer, else `cloud` (environments.ts).
  peerKinds?: Record<string, "ssh" | "cloud">;
  /// Workspace registry ID of each peer leased by a Cloud link.
  peerCloudRegistries?: Record<string, string>;
  /// Peer connected flag, per `_acpmux/status` (environments.ts).
  peerConnected?: Record<string, boolean>;
  /// Peer link state (`connected`, `reconnecting`, …), per `_acpmux/status` (environments.ts).
  peerStates?: Record<string, string>;
  /// Each peer's full link state (`link`, `cause`, `nextRetryAt`, …) from a daemon that sends it
  /// (linkState.ts); drawn by the composer's machine row (peerLink.ts).
  peerLinks?: Record<string, PeerLinkDetail>;
  /// Cached one-minute resource reading per peer, bounded by the pane's native status filter.
  peerResources?: Record<string, MachineResources>;
  /// Peer group (`peers[].group`, environments.ts peerGroupsFromStatus): own or agent.
  peerGroups?: Record<string, PeerGroup>;
  /// Configured default target machine (`defaultMachine`) from `_acpmux/peers` / `_acpmux/status`.
  defaultMachine?: string | null;
  /// Open chat is a fork: seq of its `forked` event, where copied history ends (cx-ncc.61).
  forkedAtSeq?: number;
  /// Chat's newest held surge snapshot (conversation/surgeHold.ts), for Session Info's
  /// Background tasks row (session-info/agentSide.ts).
  surge?: SurgeHold;
  summary?: {
    sessionId: string;
    cwd?: string;
    turnCount?: number;
    /// Context tokens used from the agent's last usage update, plus `setup`: the share taken
    /// before the conversation (prompt, tools, memory), when reported (`_meta.acpmux.setup`).
    usage?: {
      used: number;
      size: number;
      setup?: number;
      /// When the prompt cache lapses (unix ms; acpmux claude_stdio/prompt_cache.rs).
      cacheExpiresAt?: number;
    };
    /// Context by category from Claude Code's /context after the last turn (acpmux
    /// `contextBreakdown`); unset for other harnesses. Lists keep the 50 largest rows.
    contextBreakdown?: AcpmuxContextBreakdown;
    /// Session spend (acpmux `usageStats`, usageStats.ts): 24h tokens and cost, autocompact cap,
    /// subagents. Unset without a readable transcript.
    usageStats?: SessionUsageStats;
    /// Incremental per-turn wall-time and token attribution for Session Info's timeline.
    timeBreakdown?: AcpmuxTimeBreakdown;
    host?: string;
    /// From Claude Code's last init line: version, model id, route and folder, for Session Info's
    /// Environment and the `/status` card.
    sessionStart?: AcpmuxSessionStart;
    /// Machine acpmux runs the chat on (`machine`), for `/status` only; unlike `host`, set for
    /// local chats too.
    machine?: string;
    peer?: string;
    hostKind?: "local" | "cloud";
    /// Composer footer status dot items and quiet facts as acpmux decided (`composerStatus`,
    /// protocol/composer_status.rs); absent from older acpmux. Read via composerStatusModel.ts
    /// `readComposerStatus`, which treats null as absent.
    composerStatus?: ComposerStatus;
    /// Auto chat state (acpmux `autoSession`, autoSession/autoSession.ts); unset without Auto,
    /// and the pane then draws nothing of it.
    autoSession?: AutoSession;
    /// Folders the chat sees beside its own (acpmux `additionalDirectories`, cmux#32811).
    additionalDirectories?: readonly string[];
    branch?: string;
    worktree?: string;
    title?: string;
    /** Title origin (acpmux `titleSource`); `kept` is a fork's inherited name. */
    titleSource?: string;
    name?: string;
    /** Given name (acpmux `displayName`, "Mango"); the header shows it first. */
    displayName?: string;
    /** Names before renames, oldest first (acpmux `formerNames`): the header's "fka". */
    formerNames?: string[];
    /** Icon it set (acpmux `icon`), drawn instead of its harness mark. */
    icon?: HarnessIconSpec;
    /** Codex's persisted thread goal, if reported. */
    goal?: TaskGoal;
    /// Plan the person approved, kept while the agent builds it (acpmux `approvedPlan`,
    /// approvedPlan.ts). Unset until a plan approval is allowed.
    approvedPlan?: ApprovedPlan;
    /// A Cloud v2 chat's thread as its bridge last said it (cloudV2.ts `cloudV2Meta`); unset for every other chat.
    cloudV2?: import("./cloudV2").CloudV2Meta;
    harness?: string;
    /// Harness family acpmux files the session under (`codex`, `opencode`, ...), if stated.
    family?: string;
    model?: string;
    /// Harness metadata for `/status`; labels only, never credentials.
    agentInfo?: Record<string, unknown>;
    authSource?: string;
    baseUrl?: string;
    route?: string;
    settingsSources?: unknown;
    /// acpmux's structured limits, or the harness's own text.
    usageLimits?: AcpmuxUsageLimits | string;
    /// False when the sign-in has no plan usage limits (API key, cloud provider): `/status`
    /// hides the row. Unset: limits apply.
    usageLimitsApply?: boolean;
    /// Model the agent last reported while the pane shows an unconfirmed pick (`model`)
    /// (harnessSwitch.ts). Unset otherwise.
    confirmedModel?: string;
    effort?: string;
    /// ACP: `audio` means the harness takes voice input (mic sends its recording).
    promptCapabilities?: { image?: boolean; audio?: boolean };
    /// Agent takes a prompt mid-turn (acpmux `steering`); without it a steer stops the turn.
    steering?: boolean;
    /// acpmux's Ctrl-B (`_acpmux/process/background`) moves running work: Claude Code chats,
    /// whatever the harness name (`backgroundsWork`).
    backgroundsWork?: boolean;
    /// A turn failed: queued prompts wait until the user resumes (acpmux `queuePaused`).
    queuePaused?: boolean;
    /// The account's rate limit holds every turn until this time (Unix ms): what is sent meanwhile
    /// queues and goes in as one turn at the reset (acpmux `rateLimitedUntil`, hub/rate_hold.rs).
    rateLimitedUntil?: number;
    /// Family (`claude`, `codex`) of another app's conversation this chat only shows (acpmux
    /// `watching`): no prompt goes until the user takes over.
    watching?: string;
    /// Harness's own session id (Claude Code's, Codex's thread id), if known: Move to Terminal
    /// resumes it (header/terminalMoveRow.ts).
    agentSessionId?: string;
    /// Watched Claude/Codex desktop session acpmux delivers replies into (`bridgedWatch`): replies
    /// go to the app, taking nothing over.
    bridged?: boolean;
    /// A terminal holds this chat's own conversation (`heldByTerminal`): one process at a time runs it, so the
    /// chat takes no reply until it takes the conversation back (Switch to Chat, a reply, or the terminal's
    /// agent ending).
    held?: boolean;
    /// Chat handed to a cmux terminal (`terminalWatch`): both are live views of one session, so
    /// the chat takes prompts (into the terminal's harness) with no View Only banner.
    terminal?: boolean;
    /// MCP servers the harness loaded (acpmux `mcpServers`, from Claude Code's system/init);
    /// unset when none reported (every ACP harness).
    mcpServers?: { name: string; status: "connected" | "failed" | "pending" }[];
    /// Concurrent-turn limit for chats its agent started (acpmux `subsessionLimits`, from the
    /// attach reply detail and `limits` records); unset without it.
    subsessionLimits?: SubsessionLimits;
    status?: string;
    /** Daemon silence signal; no client threshold or timer. */
    stalledSince?: number;
    loopEpisode?: {
      episodeId: number;
      since: number;
      count: number;
      diagnosis: string;
      hint: string;
    };
    enforcement?: Enforcement;
    openCodeAccess?: boolean;
    modes?: {
      availableModes: { id: string; name?: string; description?: string }[];
      currentModeId?: string;
    };
    /** Owning daemon's resolved effort while this new session awaits its options. */
    pendingEffort?: string;
    configOptions?: {
      id: string;
      name?: string;
      category?: string;
      currentValue?: string;
      options: { value: string; name?: string; description?: string }[];
    }[];
    /// The chat's tools (acpmux `tools`, cx-thur3) and whether `_acpmux/set_tools` can change them.
    tools?: ChatTool[];
    toolsMutable?: boolean;
  };
  connection: string;
  /** First request past its progress threshold while the socket stayed open. */
  daemonWaitingSince?: number;
  /// Origin acpmux names in `initialize` (`_meta.acpmux.origin`): `remote` gets Web rules (no
  /// Codex/opencode, remoteEditing.ts). `pending` awaits initialize. `unknown` is a reply without a usable origin.
  /// Unset in fixtures.
  origin?: "local" | "remote" | "peer" | "pending" | "unknown";
  /// Connection takes the folder trust answer despite being `remote`: the app's wire to another
  /// machine lists `acp.trust.set` (cx-1bhjj); acpmux never does, so remote browsers can't answer.
  answersTrust?: boolean;
  /// Wire to a chat on the person's OWN Cloud machine: the Cloud API said the caller owns it
  /// (`vmKind: "owner"`), rechecked by the daemon at each start. A disposable own VM is its own
  /// boundary, so Codex and opencode chats go there (remoteEditing.ts). Never set for team
  /// machines, others' computers or remote browsers.
  ownerCloud?: boolean;
  /// Composer only: first send starts this new chat on a Cloud machine (`cloud.startChat`), not
  /// this Mac; that machine decides the start mode.
  startsOnCloud?: true;
  /// Composer only: Auto is picked and its first send may start on Cloud. Uses Cloud's model
  /// picker (cloudAgentPick.ts), one pick for Cloud and Auto, apart from This Mac's; local Auto
  /// starts on the same pick.
  cloudPicker?: true;
  /// Composer only, with `startsOnCloud`: permission mode for the Cloud start (cloudModePick.ts),
  /// carried by the send (`CloudStart.mode`).
  cloudStartMode?: string;
  /// acpmux reconnects a failed Claude Code MCP server: `initialize` lists
  /// `_acpmux/mcp/reconnect` (older acpmux lacks it), so Session Info's Connectors offer Reconnect.
  reconnectsMcp?: boolean;
  /// Client has read the daemon's chat list once: `sessions` is the daemon's, not the initial
  /// empty list (newtab/chatStore.ts publishes only such a list).
  listedSessions?: true;
  /// With `listedSessions`: `sessions` is only the newest window (first `SESSION_PAGE` rows and
  /// changes; sessionPages.ts `holdsAll` false), saying nothing of chats older than its oldest
  /// row (newtab/chatStore.ts merges it).
  sessionsWindowed?: true;
  /// Page drew the chat from a kept tail (tailCache.ts), not acpmux's attach, so rows showed in
  /// the open's first frame. Read by the host in the first-paint report: a cold read fades in,
  /// this shows in one frame (AgentPaneView+Loading.swift).
  drewKeptTail?: true;
  /// Kept tail ends inside a turn (kept while it ran, e.g. revive after update) and neither list
  /// nor attach has said if it still runs. The transcript draws it as running so the attach moves
  /// nothing; `isWorking` stays false, so no Stop, clock or queue acts (Leo, 2026-11-24, on a
  /// revive: "tons of layout shifts ... juts show the latest bit").
  tailMidTurn?: true;
  /// Chat opened from acpmux's settled view (`settled-attach-v1`, cmuxterm-hq#9655): where the
  /// frame ends and the turn ends a fork can use. The page tells the host once drawn
  /// (`pane.painted` with `settled: true`).
  settled?: { lastSeq: number; forkSeqs: readonly number[] };
  /// Selected peer chat is drawn from the Mac's copy (peerCopy.ts), not yet read from its
  /// machine; `offline` when that machine doesn't answer, marking it possibly stale.
  peerCopy?: import("./peerCopy").PeerCopyState;
  /// Selected chat's rows are in this snapshot (attach page or kept tail), or none selected:
  /// first-paint report may say the chat is drawn (App.tsx `chatDrawn`).
  chatRead?: true;
  /// acpmux's attach answered: rows and running turn are acpmux's, not just a kept tail's (which
  /// lacks whether a turn runs). App.tsx holds the last launch's copy while it shows a running
  /// turn the tail can't draw.
  chatAttached?: true;
  sessionId?: string;
  isWorking: boolean;
  /// Current turn's daemon start time, session clock. Unset when no turn runs.
  turnStartedAtMs?: number;
  /// Latest daemon timestamp when acpmux heard the model answer in the running turn (`turn_alive`
  /// with `progress: "modelAnswered"` or `turn_heard`), session clock. Unset before heard or idle.
  turnModelHeardAtMs?: number;
  /**
   * Agent's guess at the next prompt (acpmux `prompt_suggestion`, Claude Code's prompt
   * suggestions), for composer ghost text: set only between turns, with no newer prompt or turn
   * start, never during replay. `seq` is its record's, to tell suggestions apart. Older acpmux
   * sends none.
   */
  promptSuggestion?: { text: string; seq: number };
  /// Count of shown chat's turn ends this client saw; only grows, so an end is seen even when
  /// React renders a start and end as one (App.tsx `pane.tabState`).
  turnsEnded?: number;
  /// Running turn's output tokens so far, summed over model calls incl. subagents (direct.ts
  /// `turnTokens`); unset if the harness doesn't report each call or the start was missed.
  turnTokens?: number;
  /// `turnTokens` beside what calls read, when every call named its tokens (`inputTokens`,
  /// `cachedReadTokens`, `cachedWriteTokens`, `outputTokens`; claude_stdio/inbound.rs); else unset.
  turnTokenSplit?: TurnTokenSplit;
  /// Stop (or Esc) sent, turn not yet ended (direct.ts `cancel`): Stop shows it is stopping so a
  /// press never looks ignored.
  stopping?: true;
  /// Prompt of the running turn by its root (direct.ts `turnPrompt`): acpmux's continuation of a
  /// cut turn counts as it. Unset when no turn runs or the prompt is unknown.
  turnPrompt?: string;
  /// This computer's clock minus the session's, for peer sessions (SSH, Cloud) whose events use
  /// the peer's clock; unset when shared or not yet known.
  clockOffsetMs?: number;
  /// acpmux serves `acp.session.fork` (operations.ts), so turns can be forked.
  canFork?: boolean;
  /// acpmux forks a subagent's context into its own chat (`acp.session.fork.subagent.v1`):
  /// subagent chips offer Fork with <model>… / <mode>… (SubagentForkChips.tsx).
  canForkSubagent?: true;
  /// Chat's own machine (Cloud or SSH) opens its side chats there: New side chat and `/side`
  /// (direct.ts `sideChatOnMachine`).
  sideChatOnMachine?: true;
  /// acpmux serves the owner's Approve/Decline of a guest's prompt (initialize `queueApproval`).
  queueApproval?: boolean;
  canHandoff?: boolean;
  handoff?: HandoffClientState;
  permissionGroups?: PermissionClientState;
  /// Prompts waiting behind the running turn, in order. `next`: sent now (⌘Return on an agent
  /// that can't steer): stops the running turn and runs next, reading as a steer (acpmux
  /// `queue_order` with `next`).
  queue: QueuedPrompt[];
  /// Latest prompts withdrawn from the queue (acpmux `queue_removed`), newest last: they never ran, so no
  /// row exists for them.
  queueWithdrawn?: readonly string[];
  /// Rows of steers the agent has not read yet (direct.ts `waitingSteers`), oldest first, only while two or
  /// more wait: the transcript draws other sessions' among them as one card.
  waitingSteers?: readonly string[];
  /// While two or more steers wait: the row of the person's newest, the only one offering Send now
  /// (direct.ts `newestOwnSteer`, conversation/PendingSteer.tsx).
  newestOwnSteer?: string;
  /// Key of the "New since you looked" mark (`SINCE_DIVIDER`); Jump to new follows it.
  sinceKey?: string;
  /// A return placed that line (chat picked, shown again, reader back): the view opens at it, not the latest
  /// message (App.tsx). Unset when a scroll up placed it.
  sinceLands?: true;
  permission?: AcpmuxPermission;
  /// How many more asks wait behind `permission`, answered one at a time; absent when none.
  permissionsWaiting?: number;
  /// Those asks in next-up order (the composer hat steps through them, question/hatModel.ts).
  permissionsQueued?: readonly AcpmuxPermission[];
  secret?: AcpmuxSecretAsk;
  /// Every chat's open permission requests for the Needs you list (needsYou/asks.ts); the same array until
  /// one comes or goes.
  asks?: WatchedAsk[];
  /// Grouped asks, which Needs you leaves to their chat's card: the chat above a sub-session draws them
  /// (subagents/childAsks.ts).
  groupedAsks?: WatchedAsk[];
  /** `unavailable`: why acpmux will not run that model (backend refused it) or harness (launcher check or
   * model probe failed). */
  catalog: {
    id: string;
    name: string;
    models: AcpmuxCatalogModel[];
    /** The harness's own model-menu ids, in its order; absent until it reports a list. */
    topModels?: string[];
    auth?: { login?: string };
    unavailable?: string;
    /** `unavailable` is only a failed model probe (timeout, rate limit): the harness may run. */
    probeFailed?: boolean;
    /** `unavailable` is a confirmed chat-start refusal (sign-in, auth: `probeErrorConfirmed`): no
     * stored catalog turns it into checking; only acpmux's answer clears it. */
    refusalConfirmed?: true;
    /** `unavailable` is the agent's own sign-in, which its login clears (`probeSignIn`,
     * recovery::probe_wants_sign_in): the picker offers that login, whatever the refusal's words. */
    signInRefusal?: true;
    /** acpmux is retrying a failed model probe (`probeChecking`, hub/probe_retry.rs): unknown, never
     * unavailable. The picker says Checking… */
    checking?: true;
    /** `_acpmux/harnesses` named no default harness (default_harness.rs): New Tab starts on no agent until
     * one is picked. */
    noDefault?: true;
    pickable?: boolean;
    /** Declared launcher or route kind; routers cannot represent a harness family. */
    kind?: string;
    endpoint?: true;
    /** acpmux's `_acpmux/harnesses` `family`: joins the harness to a catalog harness. */
    family?: string;
    /** `_acpmux/harnesses` `icon`: the profile's own value (brand id, emoji, SF Symbol name or file path).
     * Draw `iconSpec`, not this. */
    icon?: string;
    /** `_acpmux/harnesses` `iconSpec`: the one icon acpmux resolved. */
    iconSpec?: HarnessIconSpec;
    /** Its chats report no permission modes (`_acpmux/harnesses` `reported`, permissionModes.ts): Pi's ACP
     * modes only copy its thinking levels. Absent while unknown. */
    modeless?: true;
    /** Its chats or startup probe report permission modes (`reported`, permissionModes.ts). Absent while
     * unknown or none. */
    reportsModes?: true;
    /** Those modes (`reported.modes`): a new chat's Mode menu before any chat of the harness is open.
     * Present with `reportsModes`. */
    reportedModes?: { id: string; name?: string; description?: string }[];
    /** Mode the harness's own `session/new` starts in when acpmux sets none (`reported.startModeId`):
     * Antigravity's Default. */
    ownStartMode?: string;
    /** `_acpmux/harnesses` `start`: model and effort a new chat starts on (saved pick, else catalog default;
     * start_defaults.rs). */
    start?: {
      model?: string;
      effort?: string;
      modelSource?: StartSource;
      effortSource?: StartSource;
      /** The person's level (Settings row, else saved pick) that `model` does not offer, so the chat starts on
       * `effort`: shown on the chip, never dropped quietly (Leo 2026-11-28:
       * "Never silently change the model when reasoning effort is unsupported; show the
       * incompatibility and keep the human's choice."). */
      effortUnfit?: { effort: string; model: string };
      /** New Tab's own start model when it differs from `model`: same chain without the saved default a chat
       * pick rewrites (Leo 2026-11-27: "it should purely just be new tab"). Empty when nothing names one. */
      newTab?: {
        model?: string;
        modelSource?: StartSource;
        effort?: string;
        effortUnfit?: { effort: string; model: string };
      };
    };
    /** Profile from the chat's folder (`<folder>/.cmux/harnesses/<id>.toml`) and its state: enabled, awaiting
     * Enable, awaiting Trust, or broken (`diagnostic`: first problem). Global harnesses have none. */
    folder?: {
      folder: string;
      path?: string;
      state: "enabled" | "needs-enable" | "needs-trust" | "error";
      diagnostic?: string;
    };
  }[];
  canLoadOlder: boolean;
  /**
   * True while `canLoadOlder` reflects only pre-turn metadata (e.g. `available_commands_update` exceeding
   * `FIRST_PAGE_BYTES`), with zero older user turns left (`turnCount <= 0`, all turns already loaded, or
   * the prompt index completed with none). Short chats start at the top instead of anchoring to the foot.
   */
  noOlderTurns?: boolean;
  /**
   * True when older history pages in as whole-turn windows (the daemon offers `turn-window-v1`, direct.ts
   * `pagesByTurnWindow`): the room above the rows covers the next window only, not the whole chat. Absent with
   * an older daemon, which keeps the `beforeSeq` page and the whole-chat scrollbar.
   */
  turnWindowHistory?: boolean;
  /**
   * Prompts older than the held rows, from acpmux's prompt index (one read at open): the thread rail lays
   * out every turn from the first frame, and later pages fill in instead of adding ticks. Each is a `user`
   * row (`user-<seq>`, promptId, start of text). Absent while unread or with no older history.
   */
  earlierPrompts?: PromptHeads;
  /**
   * Prompt count from the summary (`turnCount`) while the pane lacks some prompts (index unanswered or
   * absent) and older history remains: the thread rail sizes to it. Absent once `earlierPrompts` is read.
   */
  promptCount?: number;
  /** Oldest event seq held: moves with each older read, even one that drew no row. */
  historyFrom?: number;
  /**
   * Time of the oldest held event. A row older than it left with records an open chat let go (direct.ts
   * `shedOlderHeld`), so the view drops it (conversation/turns.ts `retainVisibleReplies`).
   */
  heldFromAt?: number;
  /**
   * The chat continues past the rows: a reader scrolled far up holds a window, whose newest records are read
   * again near its end (direct.ts `loadNewer`) or with the newest page on `returnToLatest`. Absent when the
   * rows reach the chat's end.
   */
  canLoadNewer?: boolean;
  /** Newest event seq held while `canLoadNewer`: moves with each newer read. */
  historyThrough?: number;
  /**
   * Prompts newer than the rows while `canLoadNewer`, like `earlierPrompts` for older ones: the thread rail
   * keeps their ticks after the held ones.
   */
  laterPrompts?: PromptHeads;
  /** The agent's slash commands for the composer's `/` menu. */
  commands?: SlashCommand[];
  /** A harness switch drawn ahead of acpmux (harnessSwitch.ts): starting, deferred to the next turn while
   * one streams, or failed with acpmux's reason. */
  switching?: {
    harness: string;
    name: string;
    phase: "starting" | "deferred" | "failed";
    error?: string;
    /// Start refusal code for the failed card's one-click way out (startRefusal.ts).
    code?: string;
    /// `agent_session.sign_in_required` for an expired sign-in (`errorKind` `auth.expired`).
    signInExpired?: true;
    /// What failed, in one line, for the failed card's Details (startFailure.ts).
    cause?: string;
  };
  /** A `cmux://session/<id>` link named this session and the daemon has none: the pane says so instead of
   * showing another chat. Unset once a session is selected. */
  missingSession?: string;
  openRefusal?: ChatOpenRefusal;
  /** Why `missingSession` is missing: deleted, or on a machine not connected (or still connecting, shown as
   * loading). chatUnavailable.ts. */
  unavailable?: ChatUnavailable;
  /** Why `missingSession` is set (reported to the app log as `chat.missing`). */
  missingReason?: MissingSessionReason;
  /** The adopted outside chat is open in another process (acpmux `adopt.live`): the pane offers Open Anyway,
   * and Fork It if the harness can fork. `command` is the holding process, if found. Unset once a choice is
   * sent. */
  liveChat?: { canFork: boolean; command?: string };
  /** Take Over of a watched chat refused because the other app still runs it (`adopt.live`): offers Open
   * Anyway, and Fork It when the harness can fork. */
  liveTakeOver?: { canFork: boolean; command?: string };
};

export type PreparedRow = {
  text: string;
  /// The row's markdown blocks as the estimator measures them (conversation/Markdown.tsx draws them).
  blocks: Token[];
  /// For a growing row (streaming reply): blocks closed before the last safe boundary (lastBlockBoundary)
  /// and where they end; only the text after is lexed again.
  closedBlocks: Token[];
  closedEnd: number;
  /// The characters the last update lexed (tests, perf).
  lexedLength: number;
  /// Blocks the last update measured (tests, perf): those closed since, and the tail's.
  measuredBlocks?: number;
  /// Measured text by source, kept across a streaming row's versions; null where unmeasurable.
  prepared: Map<string, PreparedText | null>;
  /// A plain user row's final line height, keyed by text, font, line height and width.
  plainHeight?: { key: string; height: number };
  /// Summed heights of the first `count` closed blocks (`last` the last), at the width and metrics `key`
  /// names, and the prepared texts they read: a streaming reply measures only new closed blocks and its tail.
  closedHeight?: { key: string; count: number; last: Token | undefined; height: number; used: Set<string> };
};

export type ConversationLayout = {
  tops: Float64Array;
  heights: Float64Array;
  totalHeight: number;
  /// Container-owned space before each content row; hover-only footers own none.
  gaps?: Float64Array;
  /// Each row's kind for the gap rules (transcriptGrid.ts rowMark): prompts, messages, live line, so
  /// skipping DOM-empty rows picks the same gaps.
  marks?: Uint8Array;
  /// Composer gap under the last drawn row (transcriptGrid.ts tailGap).
  tailGap?: number;
  /// Interface scale the gaps were placed at (transcriptGrid.ts gridScale).
  scale?: number;
  /// Transcript look's gap factor (chatDisplay.ts transcriptGapScale), when not 1.
  gapScale?: number;
  /// Over a floating stack, the band under the last row before the rest gap: a trailing turn footer's action
  /// row lies there (transcriptGrid.ts restBand).
  restBand?: number;
  /// Room above the first row for unloaded history (conversation/olderReserve.ts); every top and the total
  /// include it. Absent is 0.
  origin?: number;
  /// Some row keeps its height from another width (layoutConversation `near`), so tops below it are not this
  /// width's: don't keep them as measured (transcriptHeights.ts keepPromptTops).
  remembered?: true;
  /// Cold-open layout (layoutConversation `roughAbove`): rows above the measured end hold rough heights
  /// until the whole chat is laid out after first paint. Also `remembered`.
  rough?: true;
  /// Session kept thoughts visible in Normal mode (Gemini / Antigravity) when laid out.
  keepThoughts?: true;
};

/// Metrics of conversation/conversation.css (`--cv-font-size`, `--cv-line-height`, `.cv-*`): text font,
/// line and code sizes follow the user's chat look (chatDisplay.ts); default 14px system-ui on 22.75px
/// lines, 12px code on 20px lines.
/// A reply or prompt is measured in its own text (look's `reply.*`, `userMessage.font*`; ChatMetrics
/// `reply`, `prompt`), as conversation.css rebinds them in `.cv-reply` and `.cv-user__bubble`.
let cachedMetricsBase: ChatMetrics | undefined;
let cachedReplyMetrics: ChatMetrics | undefined;
let cachedPromptMetrics: ChatMetrics | undefined;
const metrics = (): ChatMetrics => {
  const base = currentChatMetrics();
  if (measuringPart === null) return base;
  if (base !== cachedMetricsBase) {
    cachedMetricsBase = base;
    cachedReplyMetrics = { ...base, lineHeight: base.reply.lineHeight };
    cachedPromptMetrics = { ...base, measureFont: base.prompt.measureFont, lineHeight: base.prompt.lineHeight };
  }
  // A reply's prose measures in `replyMeasureFont` (proseFont); its line is the reply's own.
  return measuringPart === "reply" ? cachedReplyMetrics! : cachedPromptMetrics!;
};
/// Which part's row is being measured: the agent's reply (font set apart by a pack or look, chatDisplay.ts
/// `replyMeasureFont`, `.cv-reply`) or the person's prompt; layoutConversation sets it per row.
let measuringPart: "reply" | "prompt" | null = null;
/// Canvas font of the text measured: the reply's during a reply, else the chat's (or prompt's).
const proseFont = () => (measuringPart === "reply" ? metrics().replyMeasureFont : metrics().measureFont);
/// Codex's user bubble has 10px padding per side at the chat's density text scale (`.cv-user__bubble`:
/// grid Interface Size scale times the bubble's own). A look's padding (transcriptLook.ts userBubbleBox)
/// replaces the 10.
const userBubblePadding = () =>
  2 * (userBubbleBox(chatDisplay().transcriptLook).padBlock ?? 2.5 * gridLength("base")) * chatDensityTextScale();
/// Status line under a queued prompt (`.cv-user__status`: 4px above a 16px line).
const USER_STATUS_HEIGHT = 20;
/// Transcript rhythm (`--cv-meta-gap`, `--cv-meta-row`, `--cv-message-gap`, `--cv-turn-gap` in
/// conversation.css): meta row 4px under its message on a 24px line, 8px between messages, 16px between
/// turns.
const META_GAP = 0;
/// Grid lengths scale with Interface Size like their CSS tokens (desktop.css `calc(Npx *
/// var(--cmux-interface-scale, 1))`). layoutConversation sets the factor once per pass.
let chromeScale = 1;
const META_ROW_PT = gridLength("transcript-action-control");
const metaRow = () => META_ROW_PT * chromeScale;
/// A reply footer's line: its 32 buttons (transcriptGrid.ts `TRANSCRIPT_FOOTER_CONTROL`).
const footerRow = () => TRANSCRIPT_FOOTER_CONTROL * chromeScale;
/// A prompt's response annotations chip row over its bubble (UserBubble.tsx, annotations.css): the
/// 32 chip and its 8 gap.
const annotationChipRow = () => 40 * chromeScale;
/// Connect GitHub card above a footer: its line and button, in the failure card's padding.
const GITHUB_CONNECT_CARD = 56;
const MESSAGE_GAP = 0;
/// A collapsed sub-session disclosure (subagents/AgentCard.css): one 26px line plus rhythm margins.
/// Expanded Markdown is measured by the virtual transcript once opened.
const cardHeight = (_state: string) => 32;

/// Compact tool run rhythm (`conversation.css --cv-tool-row-height` and its run bottom gap).
const TOOL_RUN_TOP = 0;
/// A step row: tool run, live run line over its work, or one-line row (transcriptGrid.ts MARK_STEP).
const isStepRow = (row: AcpmuxRow) =>
  row.kind === "activity" ||
  row.kind === SUBAGENT_ROW ||
  (row.kind === SUBAGENTS && !isRunGroup(row)) ||
  isWorkedLine(row) ||
  isLineRow(row);
/// The running turn's live line, drawn as its last row (`below`, conversation/turns.ts).
export const isLiveLine = (row: AcpmuxRow) => row.below === true && (row.kind === WORKING || row.kind === THINKING);
/// The live line (`below`) right under a step row or status row ("Subagent finished", "Scheduled check",
/// compaction): box and gap are transcriptGrid.ts's (TRANSCRIPT_LIVE_STEP_BOX, MARK_LIVE_STEP;
/// `.acpmux-row--below.acpmux-row--after-step`); waiting messages' head draws over it (pendingMessages.ts
/// `withWaitingRows`). Under a status row it took the footer's slot, 55 and 70 from neighbours (Leo,
/// 2026-11-03: "this is pretty bad spacing and formatting"; design/transcript-spacing.md rule 3).
export const isLiveStep = (row: AcpmuxRow, prev: AcpmuxRow | undefined) =>
  isLiveLine(row) && prev !== undefined && (isStepRow(prev) || isStatusRow(prev));
/// The live line under a step row that ends on a thought (transcriptGrid.ts MARK_LIVE_THOUGHT): it stands the
/// run gap the following reply stands, so the reply takes its place and nothing above it moves.
export const isLiveThought = (row: AcpmuxRow, prev: AcpmuxRow | undefined) => {
  if (prev?.kind !== "activity" || !isLiveStep(row, prev)) return false;
  const last = prev.items?.at(-1);
  return last !== undefined && isThought(last);
};
/// A row's kind for the gap rules (transcriptGrid.ts transcriptGap), `prev` the drawn row above.
/// A live line under a step is MARK_LIVE_STEP, not a flush step. `above` (the row over `prev`) tells a received
/// line under its own turn's "Working for" from one opening its turn (`headsIncomingTurn`).
export const gridMark = (row: AcpmuxRow, prev: AcpmuxRow | undefined, above?: AcpmuxRow): number =>
  ((wokenUnderFooter(row, prev) && wokenGapLook() === "tail") || noticeUnderFooter(row, prev)
    ? MARK_STATUS
    : rowGridMark(row, prev)) |
  (opensBackgroundTurn(row, prev) ? MARK_OPENS_TURN : 0) |
  (headsIncomingTurn(row, prev, above) ? MARK_HEADS_TURN : 0) |
  (topsIncomingTurn(row, prev) ? MARK_TOPS_TURN : 0);
/// Whether `row` tops a turn another agent's line opened, under the prior turn's last reply
/// (transcriptGrid.ts MARK_TOPS_TURN): that notice or message (not a steer into the running turn), or the turn's
/// "Working for" / "Worked for" line over it. A person's prompt has its own mark. O(1).
const topsIncomingTurn = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  prev !== undefined &&
  prev.kind === "assistant" &&
  (prev.text?.length ?? 0) > 0 &&
  (isWorkedLine(row) ||
    (row.kind === "user" &&
      (row.incoming !== undefined || row.received !== undefined) &&
      row.incoming?.kind !== "hidden" &&
      row.steer === undefined));
/// Whether `row` heads a turn another agent's line opened (transcriptGrid.ts MARK_HEADS_TURN): the
/// running turn's live line right under that notice or message, or the notice or message itself right
/// under the closed "Worked for" line of a turn that ended on work (its footer draws nothing), where it
/// stood flush as that turn's last step. Under an opened "Worked for" the message is that fold's own
/// entry (the message that opened its turn, folded in as its first entry, turns.ts `foldsPrompt`, or one
/// received mid-turn): an activity row, flush as a tool row is there. With the head gap it stood 16
/// under the fold's rule, over its "Sent to" (Leo, 2026-11-22 08:29Z, ST-02: "this one seems to have an
/// unnecessary gap due to being a recieved message. these aren't categorized properly under our tool
/// call formatting"; sim scenario `received-sent-as-activity`). O(1).
/// Neither when the line sits under its own turn's "Working for" / "Worked for" (`worked-<its id>`,
/// conversation/turns.ts): that line already heads the turn, and the received line is one step of
/// its work, flush under it on the tool rows' pitch, with the live line a step's gap under it. The
/// head gap there drew it as a prompt, 16 under the turn's line and 16 over "Thinking" (Leo,
/// 2026-11-22: "sometimes you get these way-too-big gaps. i think it's the message recieving not
/// properly getting treated like the tool call ish thing it should be and instead as if it were a
/// message?"; sim/scenarios.ts `incoming-message-turn`, rule (d)).
const headsIncomingTurn = (row: AcpmuxRow, prev: AcpmuxRow | undefined, above?: AcpmuxRow): boolean =>
  prev !== undefined &&
  (prev.kind === "user"
    ? isLiveLine(row) && isStatusRow(prev) && !isOwnTurnLine(above, prev)
    : prev.kind === "worked" &&
      prev.foldOpen !== true &&
      row.kind === "user" &&
      isStatusRow(row) &&
      !(prev.turnPhase === "running" && isOwnTurnLine(prev, row)));
/// Under its own turn's closed "Worked for" the line still opens the next turn: the head gap stays
/// (test/received-sent-activity-gap.test.ts, ST-02); only the running header takes it as a step.
/// Whether `line` is the "Working for" / "Worked for" line of the turn `user` opened. O(1).
const isOwnTurnLine = (line: AcpmuxRow | undefined, user: AcpmuxRow): boolean =>
  line !== undefined && isWorkedLine(line) && line.id === `${WORKED}-${user.id}`;
/// Whether `row` is a notice line ("Background command finished", a task end that woke the agent) right under the
/// previous turn's footer row: like a status line it opens the woken turn flush under the footer
/// (transcriptGrid.ts). Another agent's message keeps its own gap (footer-to-received). O(1).
/// The footer check goes first: `incoming` is read only for a row under a footer row, so the pass stays one
/// `incoming` read per row (rowLayoutLinearity.test.ts "bookkeeping runs are visited linearly").
const noticeUnderFooter = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  row.kind === "user" &&
  prev !== undefined &&
  rowMark(prev) === MARK_FOOTER_ROW &&
  !row.received &&
  row.incoming?.kind === "notice";
/// Whether `row` is the first tool row of a turn the agent ran on its own, right under the previous turn's footer
/// row: a background task's end woke the agent, and the task's line between draws nothing (backgroundTurns.ts
/// `drawsBackgroundLine`). O(1).
const wokenUnderFooter = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  row.kind === "activity" &&
  row.inBackground !== undefined &&
  prev !== undefined &&
  prev.inBackground !== row.inBackground &&
  rowMark(prev) === MARK_FOOTER_ROW;
/// Every look the page can set that a row's mark, gap or height reads (`<html data-woken-gap>`,
/// `data-live-gap`, `data-row-gap`, `data-rest-gap`: wokenGapLook, transcriptGrid.ts liveGapLook and
/// rowGapLook, restRoom), as one string: a layout made under another is not one to take rows from
/// (conversation/layoutCarry.ts). Once per layout.
function pageLooks(): string {
  if (typeof document === "undefined") return "";
  const set = document.documentElement.dataset;
  return `${set.wokenGap ?? ""}|${set.liveGap ?? ""}|${set.rowGap ?? ""}|${set.restGap ?? ""}`;
}
/// How that row stands under the footer (gallery `agent-pane.woken-turn-gap`, `<html data-woken-gap>`): `block`
/// (shipped), the block gap any row under a footer stands; `turn`, the earlier turn gap; `tail`, flush like a status
/// line, in the hidden line's place. Read only for such a row.
export function wokenGapLook(): "block" | "turn" | "tail" {
  const set = typeof document === "undefined" ? undefined : document.documentElement.dataset.wokenGap;
  return set === "turn" || set === "tail" ? set : "block";
}
/// Whether `row` is the first drawn row of a turn the agent ran on its own that draws as its own
/// turn (a reply or a tool run with no background line over it, backgroundTurns.ts
/// `foldsBackground`): `prev`, the drawn row above, is neither its line nor one of its rows. O(1).
/// Right under "Worked for" it opens nothing: that line is the turn's header and keeps its own room
/// under its rule (transcriptGrid.ts MARK_WORKED), so a turn gap there doubled it (Leo, 2026-11-10:
/// "too much space in between here"). Right under a subagent's start line it opens nothing either:
/// that line says the agent started it, so nothing under it reads as the subagent's words, and the
/// reply keeps the run gap a reply has under any status line, whichever turn it came in (Leo,
/// 2026-11-14: "the spacing after the subagent starting is inconsistent? it grows too big"). Right
/// under a received line (a background task's notice, another agent's message) it opens nothing
/// either: that line is what the agent answers with the turn, its prompt, and a prompt is never
/// tracked as the turn's row (direct.ts), so the run under it took the 32 turn gap where every other
/// line in the group sits flush on the 22 pitch (Leo, 2026-11-16: "why is the background task space
/// after so big"; test/agent-pane-worked-group-pitch-browser.test.ts).
/// A tool row right under the ended turn's footer row opens nothing either (`wokenUnderFooter`): the
/// footer already closes the turn above, and the turn gap over a muted tool row, with no prompt in
/// it, left an empty band the hidden task line seemed to leave behind (Leo, 2026-11-15: "idk it
/// loads funny sometimes"). A reply there keeps the turn gap, as a prompt has.
export const opensBackgroundTurn = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  row.inBackground !== undefined &&
  !(wokenUnderFooter(row, prev) && wokenGapLook() !== "turn") &&
  (row.kind === "activity" || (row.kind === "assistant" && (row.text?.length ?? 0) > 0)) &&
  prev !== undefined &&
  prev.kind !== WORKED &&
  prev.kind !== SUBAGENT_STARTED &&
  !(prev.kind === "user" && !prev.received && isIncomingLine(prev.incoming?.kind)) &&
  prev.inBackground !== row.inBackground &&
  !(prev.kind === BACKGROUND_TURN && prev.background?.id === row.inBackground);
/// A turn's "Worked for" line, or the running turn's "Working for" (turns.ts `shapeLiveTurn`), which keeps its
/// place and room.
const isWorkedLine = (row: AcpmuxRow) => row.kind === WORKED || (row.kind === WORKING && row.below !== true);
const rowGridMark = (row: AcpmuxRow, prev: AcpmuxRow | undefined): number =>
  isWorkedLine(row)
    ? MARK_WORKED
    : isEditCard(row)
      ? MARK_CARD
      : isStepRow(row)
        ? MARK_STEP
        : isLiveStep(row, prev)
          ? isLiveThought(row, prev)
            ? MARK_LIVE_THOUGHT
            : MARK_LIVE_STEP
          : isStatusRow(row)
            ? MARK_STATUS
            : rowMark(row);
const LIVE_STEP_EDGE = "+step";
/// One-line activity rows sit one row apart top to top (design/chat-transcript.md "One-line row pitch", #29965),
/// `--cv-tool-row-height`: the 22 line plus row air (transcriptGrid.ts ROW_AIR_LOOKS), per rowMetric.ts ROW_METRIC.
/// Room around "Worked for"'s rule (rowMetric.ts `ruleAbove`, `ruleBelow`; Leo, 2026-11-17: "these are too big"),
/// conversation.css `.cv-worked.has-divider.is-toggle`; no stack gap follows (MARK_WORKED).
const WORKED_GAP_PT = ROW_METRIC.ruleAbove + ROW_METRIC.ruleBelow;
/// Read once per layout pass (layoutConversation). `--cv-tool-row-height` is 22px plus row air at every Interface
/// Size (conversation.css `:root`), so it is not scaled: scaling put a closed group's line 22 × (scale − 1) px too
/// tall.
let lineRowPt = TRANSCRIPT_LINE_ROW;
const toolRowHeight = () => (editsEstimateOn() ? lineRowPt : lineRowPt * chromeScale);
/// Estimate for an opened run's call of unknown drawn height: one row, as calls stack flush (`.cv-tools` gap 0,
/// transcriptSpacing.ts call-pitch).
const callRow = () => toolRowHeight();
/// Settings > Advanced > Experiments > Expanded Edits Estimate (`experiments.expandedEditsEstimate`, default off;
/// Leo, 2026-11-24, ask-82b08b7ed7: UI changes wait behind a switch). On: an opened edits group is estimated at its
/// diff cards (`openEditsBody`), a tool row at its 22 px line at every Interface Size. Off: the old estimates.
const editsEstimateOn = () => experimentSwitchOn("expandedEditsEstimate");
/// A later part of a running turn's long run keeps the room the run's flex gap gave its first entry
/// (conversation/runParts.ts; conversation.css `.acpmux-row--run-part`).
const runPartTop = (row: AcpmuxRow) => (isRunPart(row) ? gridLength("base") * chromeScale : 0);
const TOOL_RUN_BOTTOM = 0;
/// A one-line row that is not a tool run (`isLineRow`) draws one tool row's line, like a one-call run (#29965; Leo,
/// 2026-11-01: "doesn't make sense for these to be spaced differently"). The stack's gap is the spacing, so the
/// frame is 0.
const LINE_FRAME = TOOL_RUN_TOP + TOOL_RUN_BOTTOM;
const lineRow = () => LINE_FRAME + toolRowHeight();
/// A message row (a send, SentMessageLine.tsx, AgentMessageRow.tsx; a received line; a folded group's head): one
/// tool row (default single look, conversation/messageLineLook.ts); in the stacked gallery look, plus its first
/// line's own line while shut and non-empty.
const messagePreviewLine = (shown: boolean) =>
  shown && messageLineLook() === "stacked" ? MESSAGE_PREVIEW_LINE_PT * chromeScale : 0;
const messageRowHeight = (preview: boolean) => toolRowHeight() + messagePreviewLine(preview);

/// Ordinary tool rows use the compact rhythm. Notes and specialized MCP cards keep a conservative estimate until
/// their renderer reports a measured height (a wait can hold several three-line replies).
/// A short interim note in a run (conversation.css `.cv-tool-note`): text on 20px lines at the column width, plain
/// status gap above and below. It wraps, so it is estimated from its text like a reply (cmux#31148).
const NOTE_LINE = 20;
/// Room above and below a note (#30400's --cv-note-gap): the run gap, as for prose by a run, since run lines are
/// otherwise flush (conversation.css `.cv-tool-note`).
const noteGap = () => TRANSCRIPT_RUN_GAP * chromeScale;
/// Prepared texts of notes for estimates; cleared past 256, as a row's are.
const notePrepared = new Map<string, PreparedText | null>();
function noteHeight(text: string | undefined, width: number): number {
  if (notePrepared.size > 256) notePrepared.clear();
  // `.cv-tool-note` wraps with `white-space: normal`, so newlines and space runs draw as one space: measure that way,
  // not as the replies' pre-wrap.
  const flat = text?.replace(/\s+/g, " ").trim();
  const lines = flat ? textHeight(flat, width, notePrepared, undefined, NOTE_LINE) : NOTE_LINE;
  return Math.max(NOTE_LINE, lines) + 2 * noteGap();
}
/// What a step's estimate reads of the reader's open lines (transcriptDisclosureModel.ts, thoughtChoices.ts): the
/// chat (`sessionId`) and a thought's id (`thought`, TurnRows.tsx `${rowId}:thought:<n>`). Without them a step is
/// estimated closed.
type StepState = { sessionId?: string; thought?: string };

/// The chat's transcript view (transcriptView.ts) as its rows open by: Normal, Thinking (thoughts open, and the runs
/// and groups that hold one) or Verbose (every run, group and call's output open too). Read once per layout
/// (`layoutConversation`), as the scale is.
let chatView: TranscriptView = "normal";
/// Whether the chat being laid out keeps thoughts visible in Normal mode (Gemini / Antigravity),
/// matching `ToolRun.tsx` and `ToolGroupRow.tsx` (`useKeepThoughtsContext`).
let chatKeepThoughts = false;
/// Whether line `key` draws open, as `useTranscriptDisclosure` reads it (transcriptDisclosureModel.ts): the reader's
/// choices are kept per view (`<chat>#<view>` outside Normal), and `verboseOpen` lines open by default in Verbose. The
/// estimate read Normal's choices and defaults in every view, so at Verbose each run drawn open (its 228 px scroll
/// box) was estimated as its closed line, and every such row grew by that much as it mounted above the reader
/// scrolling up: the offset had to follow each one (Leo, 2026-12-10, of Lucas's screen: "a lot of tool calls in the
/// transcript e.g. from gemini and scrolling up will cause hitches up and down a little bit ... the tool calling not
/// being calculated correctly").
function lineOpen(
  sessionId: string | undefined,
  key: string,
  defaultOpen: boolean,
  verboseOpen: boolean,
  links?: Parameters<typeof disclosureOpen>[3],
): boolean {
  const session = sessionId && chatView !== "normal" ? `${sessionId}#${chatView}` : sessionId;
  return disclosureOpen(session, key, defaultOpen || (verboseOpen && chatView === "verbose"), links);
}

function activityStepHeight(item: AcpmuxActivity, width: number, state: StepState = {}): number {
  const tool = item.tool;
  if (!tool) {
    if (item.kind === "note") return noteHeight(item.text, width);
    // A done thought is one tool line (ThoughtRow.tsx, StepThought), plus its text once opened: the reader's choice,
    // kept per view, else open in Thinking and Verbose (ThoughtRow.tsx `open`).
    if (isThought(item)) {
      const open =
        state.thought !== undefined &&
        (chatView === "normal"
          ? thoughtChoices.get(state.thought) === true
          : thoughtChoices.get(`${chatView}:${state.thought}`) !== false);
      return toolRowHeight() + (open ? openThoughtBody(item.text, width) : 0);
    }
    return callRow();
  }
  // A message to another agent (SendMessage, `acpmux send`, a sub-session's `send_message`) is one tool-row line
  // (AgentMessageRow.tsx); an opened `acpmux send` draws its message under it.
  const message = agentMessage(tool);
  if (message) return messageRowHeight(Boolean(message.text.trim())) + openSendBody(tool, width, state.sessionId);
  const mcp = mcpCall(tool);
  if (mcp) {
    const subsession = subsessionCall(tool, mcp);
    if (!subsession) return callRow();
    // Each card (cardHeight), a finished one's reply (replyHeight), and the Raw toggle's row.
    if ((subsession.tool === "wait" || subsession.tool === "list") && !subsession.running)
      return Math.max(
        40,
        subsession.sessions.reduce(
          (sum, session) =>
            sum +
            cardHeight(session.state) +
            (session.reply && session.state !== "working" ? replyHeight(session.reply) : 0),
          0,
        ) + toolRowHeight(),
      );
    // A start's card, its doing line while starting, and its prompt (cut like a reply).
    if (subsession.tool === "start" && subsession.prompt)
      return cardHeight("working") + replyHeight(subsession.prompt) + toolRowHeight();
    // A message to a sub-session is the sent-message row a shell `acpmux send` draws (SubsessionCallCard.tsx SentLine,
    // SentMessageLine.tsx): one tool row.
    if (subsession.tool === "send") return messageRowHeight(Boolean(subsession.text.trim()));
    return 40;
  }
  switch (tool.kind) {
    case "execute":
      return toolRowHeight() + openShellBody(tool, width, state.sessionId);
    case "read":
    case "edit":
    case "delete":
    case "move":
    case "fileChange":
    case "search":
      return toolRowHeight() + openCallBody(tool, state.sessionId);
    // A web call's sources chip draws a 24px line 4px below it (WebSources.tsx).
    case "fetch":
      return toolRowHeight() + (webSources(tool).length ? 28 : 0) + openCallBody(tool, state.sessionId);
    default:
      return callRow();
  }
}
/// The steps of a run's `items`, each as `activityStepHeight` estimates, thoughts numbered as ToolRows does
/// (TurnRows.tsx `thoughtIds`): from `thoughts` on, `${rowId}:thought:<n>`. A quiet thought draws nothing
/// (ThoughtRow.tsx), unless it is the last of a live row (`live`), which may still stream.
function stepsHeight(
  items: readonly AcpmuxActivity[],
  width: number,
  sessionId: string | undefined,
  rowId: string,
  thoughts = 0,
  live = false,
): number {
  let height = 0;
  for (const [index, item] of items.entries()) {
    const thought = !item.tool && item.kind !== "note";
    if (thought && isQuietThought(item) && !(live && index === items.length - 1)) {
      thoughts += 1;
      continue;
    }
    const id = thought ? `${rowId}:thought:${thoughts}` : undefined;
    height += activityStepHeight(item, width, { sessionId, thought: id });
    if (thought) thoughts += 1;
  }
  return height;
}

/// Prepared texts of opened thoughts and sent messages for estimates; cleared past 256.
const openedPrepared = new Map<string, PreparedText | null>();
/// Where an opened thought's text starts: the tools' text column (conversation.css `.cv-thought__body`,
/// `--cv-tool-text-inset`).
const TOOL_TEXT_INSET_PT = 24;
/// An opened thought's text (ThoughtRow.tsx): the fold's gap, then parts on 20px lines from the text column, a title
/// 10px under the text before it (`.cv-thought__title`).
function openThoughtBody(text: string, width: number): number {
  if (openedPrepared.size > 256) openedPrepared.clear();
  const room = Math.max(80, width - TOOL_TEXT_INSET_PT * chromeScale);
  let height = gridLength("base") * chromeScale;
  let after = false;
  for (const part of thoughtParts(text.trim())) {
    const title = "title" in part;
    if (title && after) height += 10;
    height += textHeight(title ? part.title : part.text, room, openedPrepared, undefined, 20);
    after = !title;
  }
  return height;
}

/// A notice's row (rows/NoticeRow.tsx, conversation.css `.cv-notice`): one row, or for a long text (an error's
/// reason) 20px lines plus row air, so the reason is never cut off.
function noticeHeight(text: string, width: number): number {
  const line = toolRowHeight();
  if (!text) return line;
  if (openedPrepared.size > 256) openedPrepared.clear();
  const lines = textHeight(text, Math.max(80, width), openedPrepared, undefined, 20 * chromeScale);
  return Math.max(line, lines + line - 22 * chromeScale);
}

/// An opened shell call (`useRowDisclosure`, ToolRow.tsx): the fold's gap over its Shell card (ShellBlock.tsx,
/// conversation.css `.cv-shell`): 4px above, 8px below, 12px padding, 20px "Shell" label, the command's 18px lines
/// 8px under it, a failed exit code's 20px line 8px under that, then output's 18px lines 8px under, at most
/// PREVIEW_LINES before the box scrolls; a long output's Show all (toolOutputModel.ts `outputTail`, ShellBlock.tsx
/// `OutputMore`) is 4px over a 16px line, same height shown or not. Closed: nothing.
const SHELL_LINE = 18;
/// An opened call that is not a shell (ToolRow.tsx, its row disclosure; Verbose opens every one): the fold's gap over
/// its output, or its diff, on 18px lines up to PREVIEW_LINES before the box scrolls, in a card with 12px padding.
/// Closed, or with nothing to show: nothing. Before, an opened read, search, fetch or edit was its line alone, so a
/// Verbose run of them (each drawn open) was estimated a few hundred px short.
function openCallBody(tool: NonNullable<AcpmuxActivity["tool"]>, sessionId?: string): number {
  const lines = callPreviewLines(tool, lineOpen(sessionId, callDisclosureKey(tool.id), false, true), PREVIEW_LINES);
  if (!lines) return 0;
  return (gridLength("base") + 4 + 8) * chromeScale + 12 + lines * SHELL_LINE + 12;
}
function openShellBody(tool: NonNullable<AcpmuxActivity["tool"]>, width: number, sessionId?: string): number {
  if (!tool.command || !lineOpen(sessionId, callDisclosureKey(tool.id), false, true)) return 0;
  // A monospace cell is about 0.6 of the 12px font; the card's sides take 12px padding.
  const perLine = Math.max(20, Math.floor((width - 24) / 7.2));
  const command = tool.command
    .trim()
    .split("\n")
    .reduce((sum, line) => sum + Math.max(1, Math.ceil((line.length + 2) / perLine)), 0);
  const output = tool.output?.replace(/\n$/, "") ?? "";
  const lines = output ? Math.min(PREVIEW_LINES, output.split("\n").length) : 0;
  const failed = tool.exitCode !== undefined && tool.exitCode !== 0;
  const card = 12 + 20 + 8 + command * SHELL_LINE + 9 + (failed ? 28 : 0) + (lines ? 8 + lines * SHELL_LINE : 0) + 12;
  const more = output && outputTail(stripAnsi(output)) !== undefined ? gridLength("base") + 16 : 0;
  return (gridLength("base") + 4 + 8 + more) * chromeScale + card;
}

/// An opened `acpmux send` (SentMessageLine.tsx, its `send:` disclosure): the whole message in a card under its line
/// (`.cv-agentmsg__open`, 12px above and below, 12px padding, text on reply lines 62px narrower than the row), plus
/// a 24px Raw line. A message with no words (a file's) opens to Raw alone, left out here. Closed: nothing.
function openSendBody(
  tool: NonNullable<AcpmuxActivity["tool"]>,
  width: number,
  sessionId?: string,
  sends = acpmuxSendCalls(tool),
): number {
  if (!sends) return 0;
  let height = 0;
  for (const send of sends) {
    if (!send.text?.trim() || !lineOpen(sessionId, sendDisclosureKey(tool.id, send.index), false, false)) continue;
    if (openedPrepared.size > 256) openedPrepared.clear();
    height += 12 + 24 + textHeight(send.text.trim(), Math.max(80, width - 62), openedPrepared) + 24 + 12;
  }
  return height;
}

/// A folded run's lines as ToolRows draws them (TurnRows.tsx, toolGroups.ts `runStretches`): the
/// work between coordination cards folds under one summary line per stretch, and every card the run
/// keeps in sight is its own row. A run of agent-to-agent messages ("Sent to lane-a", a command,
/// "Sent to lane-b") is a line per entry, not the one summary line a run of plain work is, or each
/// such run grows by its other lines when it mounts and the scroll thumb jumps (Leo, 2026-10-25:
/// "when I'm seeing all of these agent messages back and forth, that's when it sort of, like, gets
/// confused").
/// Each stretch starts as ToolRows draws it (toolGroups.ts `stretchStart`): a folding stretch is its
/// summary line, with its steps under it when the line starts open (`runOpen`; ToolRunSteps.tsx draws
/// each call on its own line, a quiet thought not at all); another stretch is its entries, groups
/// closed or open alike.
/// A line or group the reader opened or closed (transcriptDisclosureModel.ts) is estimated as they left
/// it, read with the same key, default and links ToolRows gives it (TurnRows.tsx): the estimate is what
/// places the row whenever its drawn height is gone (another width, its fold closed and opened again,
/// history paged out and back).
/// `live`: the row is the live turn's latest, so its last entry's thought may still stream (TurnRows.tsx).
function foldedRunSteps(
  row: AcpmuxRow,
  groups: readonly ToolGroup[],
  width: number,
  sessionId?: string,
  live = false,
): number {
  // `.cv-tools` and `.cv-tool-run` stack lines flush (conversation.css), 22 apart.
  const stretches = runStretches(row, groups);
  // Thoughts are numbered from the row's earlier ones (TurnRows.tsx `thoughtIds`).
  const thoughts = thoughtIds(groups);
  return stretches.reduce((height, stretch, index) => {
    const start = stretchStart(row, stretch);
    const runKey = runDisclosureKey(stretch, row.id);
    const thinking = chatView === "thinking" || chatKeepThoughts;
    if (stretch.fold) {
      // ToolRun.tsx: Thinking (and Normal chats that keep thoughts, such as Gemini / Antigravity)
      // opens a run that holds a thought; Verbose opens every run.
      const holdsThought = thinking && stretch.items.some(isThought);
      const open = lineOpen(sessionId, runKey, start.lineOpen || holdsThought, true, {
        ...runLinks(stretch, row.id),
        members: callDisclosureKeys(stretch.items),
      });
      if (!open) return height + toolRowHeight();
      const steps = stepsHeight(stretch.items, width, sessionId, row.id, thoughts[stretch.from]);
      return height + toolRowHeight() + openRunBody(steps);
    }
    return (
      height +
      stretch.groups.reduce((sum, group, offset) => {
        const key = group.type === "group" ? groupDisclosureKey(group, stretch.from + offset, row.id) : undefined;
        // ToolGroupRow.tsx: open unless the run keeps it closed; an edits group keeps its own state.
        const edits = group.type === "group" && group.kind === "edits";
        const open =
          key !== undefined &&
          lineOpen(
            sessionId,
            key,
            (!edits && !start.groupsClosed) || (thinking && "items" in group && group.items.some(isThought)),
            true,
            {
              inherits: edits ? undefined : [runKey],
              closedBy: edits ? undefined : [runKey],
              members: callDisclosureKeys("items" in group ? group.items : [group.item]),
            },
          );
        const before = thoughts[stretch.from + offset];
        const last = live && index === stretches.length - 1 && offset === stretch.groups.length - 1;
        return sum + foldedGroupHeight(group, width, !open, sessionId, row.id, before, last);
      }, 0)
    );
  }, 0);
}

/// An opened run line's or group's body (ToolRun.tsx, ToolGroupRow.tsx): the line's gap, held inside the fold
/// (conversation.css `.cv-tools > * + .cv-fold::before`), over its steps, kept to a 56-unit (224px) scroll box
/// by the default arm (RunScroll.tsx `.cv-run-scroll`).
const RUN_SCROLL_UNITS = 56;
export function openRunBody(steps: number): number {
  const base = gridLength("base") * chromeScale;
  return base + (experimentArm(runScroll) === "box" ? Math.min(steps, RUN_SCROLL_UNITS * base) : steps);
}

/// An opened edits group's body (ToolGroupRow.tsx `kind === "edits"`): the line's gap, a diff card per changed
/// file (EditDiff.tsx), and a row per edit without a diff (delete, move); with no file, the edits' rows. No
/// scroll box.
function openEditsBody(
  items: readonly AcpmuxActivity[],
  width: number,
  sessionId?: string,
  rowId = "",
  thoughts = 0,
): number {
  const files = toolFiles(items.flatMap((item) => (item.tool ? [item.tool] : [])));
  const gap = gridLength("base") * chromeScale;
  if (!files.length) return gap + stepsHeight(items, width, sessionId, rowId, thoughts);
  const plain = items.filter((item) => !item.tool?.diffs?.length);
  return (
    gap +
    files.reduce((sum, file) => sum + editDiffHeight(file, width), 0) +
    (plain.length ? stepsHeight(plain, width, sessionId, rowId, thoughts) : 0)
  );
}

/// One changed file's diff card (EditDiff.tsx, `.cv-edit-diff`), at the lengths conversation/editDiffBox.ts gives
/// for the chat's text, code size and Interface Size: room above and below, head, and body: edit rows, the
/// separator Pierre draws before a hunk that skips lines (EditDiffLoading.tsx `editParts`, whose placeholder
/// matches the rendered height), and the scrollbar lane under unwrapped rows (`--cv-edit-diff-lane`, padded in every
/// engine). Past PREVIEW_LINES rows the body is cut to that many plus the lane (`--cv-block-cut`). An edit with no
/// line changes is its note. Wrapped (prose files, by default), a row takes as many lines as its text needs.
function editDiffHeight(file: TurnFile, width: number): number {
  const box = editDiffBox(drawnFontSize(chatDisplay()), chatCodeBlock(), chromeScale);
  const wrap = blockWrapOf(fileBlockKind(file.path));
  // The card is as wide as the group's body, inside its icon column (`.cv-tool-group`).
  const card = width - gridLength("icon-box") * chromeScale;
  let rows = 0;
  let body = 0;
  for (const edit of file.edits) {
    if (!edit.hunks.length) {
      body += box.empty;
      continue;
    }
    // Wrapped room: the card less the number column (or indicator lane) and the hanging indent
    // (sideways.ts PIERRE_BLOCK_CSS), in monospace cells.
    const room = wrap ? wrapRoom(edit, card, box.code) : undefined;
    let lastEnd = 0;
    for (const hunk of edit.hunks) {
      const kept = hunk.lines.filter((line) => line.type !== "del");
      const start = kept[0]?.newLine ?? Math.max(0, (hunk.lines.find((line) => line.type !== "add")?.oldLine ?? 1) - 1);
      if (start - 1 - lastEnd > 0) body += box.separator;
      lastEnd = start + kept.length - 1;
      for (const line of hunk.lines) {
        const lines = room ? wrappedRows(line.text, room.first, room.rest) : 1;
        rows += lines;
        body += lines * box.row;
      }
    }
  }
  if (rows > PREVIEW_LINES) body = PREVIEW_LINES * box.row + (wrap ? 0 : EDIT_DIFF_LANE);
  else if (!wrap && rows) body += EDIT_DIFF_LANE;
  return box.margins + box.head + body;
}

/// A wrapped diff row's room in monospace cells (`monoAdvance()` of the code size): card width less Pierre's
/// number column (digits, 4 at least, 3ch padding, 2px divider; as EditDiffLoading.tsx) or, unnumbered, its 6px
/// indicator lane, then the row's 1ch end padding and hanging indent: 2ch on the first line, 4ch after
/// (sideways.ts PIERRE_BLOCK_CSS).
function wrapRoom(edit: TurnFile["edits"][number], card: number, code: number): { first: number; rest: number } {
  const cell = code * monoAdvance();
  let digits = 4;
  for (const hunk of edit.hunks)
    for (const line of hunk.lines)
      digits = Math.max(digits, String(Math.max(line.newLine ?? 0, line.oldLine ?? 0)).length);
  const lead = edit.numbered ? (digits + 3) * cell + 2 : 6;
  const cells = (card - lead) / cell - 1;
  return { first: Math.max(8, Math.floor(cells - 2)), rest: Math.max(8, Math.floor(cells - 4)) };
}

/// A monospace cell's width per px of size, in the chat's code face (`--cv-mono`, or chatDisplay.ts's code font):
/// read once per font from a laid-out probe so wrapped diff rows break where the engine breaks them (Menlo and
/// SF Mono are 0.602; another advance moves a long line's wrap by a row). 0.602 where nothing lays out or the
/// font is still loading (not kept then).
const MONO_ADVANCE = 0.602;
const MAX_MONO_ADVANCE_CACHE = 32;
const monoAdvanceRead = new Map<string, number>();
function monoAdvance(): number {
  const display = chatDisplay();
  const key = display.codeFamily ?? "";
  const known = monoAdvanceRead.get(key);
  if (known !== undefined) {
    monoAdvanceRead.delete(key);
    monoAdvanceRead.set(key, known);
    return known;
  }
  if (typeof document === "undefined" || !document.body) return MONO_ADVANCE;
  const family = chatDisplayVariables(display)["--cv-mono"] ?? "var(--cv-mono)";
  const probe = document.createElement("span");
  probe.style.cssText = "position:absolute;left:-10000px;top:0;visibility:hidden;white-space:pre";
  probe.style.fontFamily = family;
  probe.textContent = "0".repeat(50);
  document.body.append(probe);
  // The probe takes the page's own size (webviews/src/ui/README.md Type scale): the advance is a share of it.
  const width = probe.getBoundingClientRect().width;
  const size = Number.parseFloat(document.defaultView?.getComputedStyle(probe).fontSize ?? "");
  probe.remove();
  const styled =
    (document.defaultView?.getComputedStyle(document.documentElement).getPropertyValue("--cv-mono").trim() ?? "") !==
    "";
  if (!styled || !(width > 0) || !(size > 0) || document.fonts?.status === "loading") return MONO_ADVANCE;
  const advance = width / (50 * size);
  monoAdvanceRead.set(key, advance);
  while (monoAdvanceRead.size > MAX_MONO_ADVANCE_CACHE) {
    monoAdvanceRead.delete(monoAdvanceRead.keys().next().value!);
  }
  return advance;
}

/// Lines `text` takes wrapped as `pre-wrap` with `break-word`: whole words while they fit, an overlong word
/// broken at line end; `first` cells on the first line, `rest` on the others.
function wrappedRows(text: string, first: number, rest: number): number {
  let rows = 1;
  let room = first;
  let used = 0;
  for (const word of text.split(" ")) {
    let left = word.length;
    if (used > 0 && used + 1 + left <= room) {
      used += 1 + left;
      continue;
    }
    if (used > 0) {
      rows += 1;
      room = rest;
    }
    while (left > room) {
      left -= room;
      rows += 1;
      room = rest;
    }
    used = left;
  }
  return rows;
}

/// An entry a folded run keeps on its own line: a group starts closed (ToolGroupRow.tsx `folded`), one line like
/// a sent message (SentMessageLine.tsx); else its calls. Open (`closed` false), a group is its line over its
/// calls; an edits group, over its files' diffs (`openEditsBody`).
/// `sessionId`, `rowId`, `thoughts` (the row's earlier thoughts) read lines the reader opened (`stepsHeight`);
/// `live`: the last thought may still stream.
function foldedGroupHeight(
  group: ToolGroup,
  width: number,
  closed = true,
  sessionId?: string,
  rowId = "",
  thoughts = 0,
  live = false,
): number {
  if (group.type === "group" && !closed && (group.kind !== "edits" || editsEstimateOn()))
    return (
      toolRowHeight() +
      (group.kind === "edits"
        ? openEditsBody(group.items, width, sessionId, rowId, thoughts)
        : openRunBody(stepsHeight(group.items, width, sessionId, rowId, thoughts)))
    );
  if (group.type === "send")
    return (
      messageRowHeight(group.send.state !== "failed" && Boolean(group.send.text?.trim() || group.send.file)) +
      openSendBody(group.item.tool!, width, sessionId, [group.send])
    );
  // A group of sends starts closed: a message row naming the recipients
  // (SentMessageLine.tsx `SentMessageGroup`, MessageGroupHead.tsx).
  if (group.type === "sendGroup") return messageRowHeight(true);
  if (group.type === "group") return toolRowHeight();
  // `.cv-tool-group` lists its calls flush too.
  const items = "items" in group ? group.items : [group.item];
  return stepsHeight(items, width, sessionId, rowId, thoughts, live);
}

/// Prepared texts of those messages; cleared past 256, as a row's are.
const receivedPrepared = new Map<string, PreparedText | null>();

/// An inbox thread's card (conversation/InboxNoticeCard.tsx) from the messages it draws (notice's, else the
/// line's, else the preview): shut, the newest message cut to CLAMPED_LINES with Show more when longer (whole
/// once shown); opened, the newest THREAD_PAGE messages ("Show earlier messages" above if more), each under
/// its head when several, or in the drill look a row per message under the back control.
function inboxThreadCard(
  sessionId: string | undefined,
  key: string,
  messages: readonly { text: string }[] | undefined,
  preview: string,
  width: number,
  newest?: string,
): number {
  // A short one-line newest message reads on the line, no card (inboxThreadRead.ts `fitsLine`).
  if (!messageOpened(sessionId, key) && fitsLine(messages?.at(-1)?.text ?? newest)) return messagePreviewLine(true);
  const { lineHeight } = metrics();
  if (receivedPrepared.size > 256) receivedPrepared.clear();
  const measure = (text: string) => (text ? textHeight(text, Math.max(80, width - 44), receivedPrepared) : lineHeight);
  // 2px above, 4px below, 8px padding each side, as an opened received message's panel.
  const panel = 2 + 4 + 16;
  if (!messageOpened(sessionId, key)) {
    // What the card draws (InboxNoticeCard.tsx `newestText`): the message read, else acpmux's newest, else the preview.
    const height = measure(messages?.at(-1)?.text ?? newest ?? preview);
    const limit = CLAMPED_LINES * lineHeight;
    if (height <= limit + 1) return panel + height;
    return panel + (messageOpened(sessionId, newestWholeKey(key)) ? height : limit) + CLAMP_MORE_HEIGHT;
  }
  const list = messages ?? [{ text: newest ?? preview }];
  // The back control's line over a 22px row per message.
  if (inboxThreadLook() === "drill" && messages) return panel + 4 + 24 + 22 * list.length;
  const shown = list.slice(-THREAD_PAGE);
  // Several messages each have a 20px head, 8px apart (`.cv-inbox__message`).
  const heads = list.length > 1 ? shown.length * lineHeight + (shown.length - 1) * 8 : 0;
  const earlier = list.length > shown.length ? CLAMP_MORE_HEIGHT + 8 : 0;
  return panel + earlier + heads + shown.reduce((sum, m) => sum + measure(m.text), 0);
}

/// A row keeps no gap on the grid (grid.md 5.5): the stack gives it.
const TURN_GAP = 0;
/// The rest gap (Leo 2026-11-01: "more space between composer and latest messages ... tho maybe not
/// as much as claude code"): from the newest row's line (turn footer action row in `restBand`,
/// transcriptGrid.ts, or the running turn's live line) to the top of the floating bottom stack. About 2.5 body
/// lines, as Codex; Claude Code leaves about 4.5. Includes the last row's turn gap; `restRoom` adds the rest.
/// leo-workspace design/chat-transcript.md.
/// settled-spacing: rest-gap (schemas/layout-grid/settled-spacing.json)
export const REST_GAP = 56;
/// What the room under the last row adds over a floating stack to the last row's turn gap. The gallery compares
/// other values via `<html data-rest-gap>` (composerRestGap.gallery.ts).
export function restRoom(): number {
  const set = typeof document === "undefined" ? undefined : document.documentElement.dataset.restGap;
  const gap = set === undefined || !Number.isFinite(Number(set)) ? REST_GAP : Number(set);
  return Math.max(0, gap - TURN_GAP);
}
/// A prompt's meta row (`.cv-user__actions`, UserBubble.tsx). Under a bubble it takes no layout height, waiting
/// or sent (design/grid.md 5.5), so sending a steer changes no height. A waiting image-only prompt has no
/// bubble, so its row (Send now first, PendingSteer.tsx) stays in flow.
const userMetaHeight = (row: AcpmuxRow) => (row.steer === "waiting" && !row.text?.trim() ? META_GAP + metaRow() : 0);
/// The author line over a shared chat's prompt (multiplayer/multiplayer.css `.cv-author`): the taller of the
/// 18 line and the face (`--cv-author-face`, five grid units, 20 at 1x, scales with the interface), plus 4 under.
const AUTHOR_LINE = 18;
const AUTHOR_FACE = 20;
const AUTHOR_GAP = 4;
const authorHeight = () => Math.max(AUTHOR_LINE, AUTHOR_FACE * chromeScale) + AUTHOR_GAP;
const chromeHeight = (row: AcpmuxRow, _actions: boolean) =>
  row.kind === "user"
    ? userBubblePadding() +
      userMetaHeight(row) +
      (row.status ? USER_STATUS_HEIGHT : 0) +
      (row.author ? authorHeight() : 0)
    : 0; // Reply controls overlay the container gap.
/// The bubble's share of its row and its side padding, which sits inside that share (border-box).
/// A transcript look's share and side padding replace them (`--cv-user-bubble-share`, `-pad-inline`).
const USER_BUBBLE_SHARE = 0.7;
const userBubbleShare = () => userBubbleBox(chatDisplay().transcriptLook).share ?? USER_BUBBLE_SHARE;
const userBubbleSides = () =>
  2 * (userBubbleBox(chatDisplay().transcriptLook).padInline ?? BUBBLE.paddingInline) * chatDensityTextScale();
/// Gap between a row's markdown blocks, list indent, and quote bar and padding.
const blockGap = () => TRANSCRIPT_INNER_GAP * chromeScale;
const LIST_INDENT = 28;
const QUOTE_INDENT = 21;
/// Code cards: 45.5px header, 12px monospace on 20px lines, never wrapping, 13px inset. An unlabeled fence has
/// no header (CodeHeader.tsx), only the inset; a box-drawing diagram's lines are 1.15 of its font
/// (`.cv-codeblock--diagram`).
const CODE_CHROME = 58.5;
const CODE_PADDING = 13;
const UNLABELED_CODE_CHROME = 2 * CODE_PADDING;
const DIAGRAM_LINE_RATIO = 1.15;
/// Text's share of a card's width: body's 13px and 1px margins plus the plain card's 8px and 12px padding
/// (`.cv-codeblock__body`, `.cv-code-plain`).
const CODE_TEXT_INSET = 34;
/// Room an unlabeled card's first line keeps for corner actions (`--cv-code-corner-reserve`, 30px each plus 5):
/// copy on a diagram; wrap and copy on a highlighted card.
const codeCornerReserve = (diagram: boolean) => (diagram ? 1 : 2) * 30 + 5;
/// Table rows: 23px lines with 17px of padding.
const TABLE_ROW_HEIGHT = 40;
const SCROLLBAR_HEIGHT = 15;
/// Generous character width where text can't be measured (no canvas).
const FALLBACK_CHAR_WIDTH = 8;
/// The chat's one column (`--cv-column`, `--cv-inset` in conversation/conversation.css): pane width up to Chat
/// Text Width (chatWidth.ts, 800px default), at least 720px or that width, centered, at least the page edge from
/// each side. `endReserve` is room a card keeps at the right (computer use live preview, `--cv-inset-end`): the
/// end moves in, the start stays.
const PAGE_EDGE = gridLength("icon-box");
/// The column's own width (`--cv-column`), before the page edge limits it.
export const transcriptColumnSpan = (paneWidth: number, { min, max }: ChatColumn = chatColumn()) =>
  Math.min(max, Math.max(min, paneWidth));
export function transcriptColumn(paneWidth: number, chat: ChatColumn = chatColumn(), endReserve = 0) {
  const column = transcriptColumnSpan(paneWidth, chat);
  const inset = Math.max(PAGE_EDGE * gridScale(), (paneWidth - column) / 2);
  const insetEnd = Math.max(inset, endReserve);
  return { inset, insetEnd, width: paneWidth - inset - insetEnd };
}
/// Where a row starts from the column's left edge (`--cv-lead`, conversation/conversation.css): the composer's +
/// glyph center less half a row's icon box (+ at composer density), less the composer card's 8px narrow outset
/// under 298px of column.
const NARROW_COMPOSER_COLUMN = 297.5;
const NARROW_COMPOSER_OUTSET = 8;
export function transcriptLead(columnWidth: number): number {
  const scale = gridScale();
  const density = Math.max(0.8, composerDensityScale() ?? scale);
  const lead = gridLength("composer-lead-center") * density - (gridLength("transcript-icon-box") * scale) / 2;
  return lead - (columnWidth < NARROW_COMPOSER_COLUMN ? NARROW_COMPOSER_OUTSET : 0);
}
function composerDensityScale(): number | undefined {
  if (typeof document === "undefined") return undefined;
  const raw = parseFloat(document.documentElement?.style?.getPropertyValue?.("--cmux-density-scale") ?? "");
  return Number.isFinite(raw) && raw > 0 ? raw : undefined;
}
export const transcriptRowWidth = (paneWidth: number, column?: ChatColumn, endReserve = 0) => {
  const { width } = transcriptColumn(paneWidth, column, endReserve);
  return Math.max(120, width - transcriptLead(width));
};

/// A setext underline (`===` or `---` alone on a line, up to 3 spaces in) on a line of `src` after its first and
/// before its first blank line: the only text marked's `lheading` can match. False: the rule cannot match; true: it may.
const SETEXT_UNDERLINE = /^ {0,3}(?:=+|-+) *$/;
export function maySetextHeading(src: string): boolean {
  let start = src.indexOf("\n") + 1;
  while (start > 0) {
    const end = src.indexOf("\n", start);
    const line = end < 0 ? src.slice(start) : src.slice(start, end);
    if (SETEXT_UNDERLINE.test(line)) return true;
    if (line.trim() === "") return false;
    start = end + 1;
  }
  return false;
}

/// marked's tokenizer, with `lheading` asked only of text that may hold a setext heading. Under JavaScriptCore
/// (WKWebView) its regex is quadratic in paragraph length when it fails (nearly always): the streaming reply's
/// open paragraph, re-lexed per token (`lexIncrementally`), spent most of its estimate there
/// (bench/markdown-estimate-lex.bench.ts). Tokens are unchanged.
class EstimateTokenizer extends Tokenizer {
  override lheading(src: string) {
    return maySetextHeading(src) ? super.lheading(src) : undefined;
  }
}

const sharedEstimateLexerOptions = { gfm: true, breaks: true, tokenizer: new EstimateTokenizer() };

/// True when `source` is guaranteed to lex as a single plain paragraph token with identical `raw` and
/// `measuredText` under GFM + `breaks: true` (no newlines, block markers, inline syntax, entities, or
/// autolinks). Streaming prose tails spend most of `layoutConversation` re-lexing the open paragraph;
/// bypassing `marked.lexer` for plain single-line tails keeps estimates identical at O(tail) char scan.
function isPlainSingleParagraph(source: string): boolean {
  const len = source.length;
  if (len === 0) return false;
  let firstNonSpace = -1;
  for (let i = 0; i < len; i += 1) {
    const c = source.charCodeAt(i);
    if (c < 32 || c === 127 || c === 160) return false;
    if (c >= 0x2000 && (c <= 0x200b || c === 0x2028 || c === 0x2029 || c === 0x3000 || c === 0xfeff)) return false;
    if (c !== 32 && firstNonSpace === -1) {
      firstNonSpace = i;
      if (i >= 4) return false;
      // Leading block markers: # > - * + = ~ ` < | ! or digit (ordered list).
      if (
        c === 35 ||
        c === 62 ||
        c === 45 ||
        c === 42 ||
        c === 43 ||
        c === 61 ||
        c === 126 ||
        c === 96 ||
        c === 60 ||
        c === 124 ||
        c === 33 ||
        (c >= 48 && c <= 57)
      ) {
        return false;
      }
    }
    // Intraword `_` between ASCII word characters cannot trigger GFM emphasis (`a_b_c`).
    if (c === 95) {
      const prev = i > 0 ? source.charCodeAt(i - 1) : 0;
      const next = i + 1 < len ? source.charCodeAt(i + 1) : 0;
      const prevWord = (prev >= 48 && prev <= 57) || (prev >= 65 && prev <= 90) || (prev >= 97 && prev <= 122);
      const nextWord = (next >= 48 && next <= 57) || (next >= 65 && next <= 90) || (next >= 97 && next <= 122);
      if (!prevWord || !nextWord) return false;
      continue;
    }
    // Inline / autolink / entity markers: ` * ~ [ ] < > \ & ! : @ |
    if (
      c === 96 ||
      c === 42 ||
      c === 126 ||
      c === 91 ||
      c === 93 ||
      c === 60 ||
      c === 62 ||
      c === 92 ||
      c === 38 ||
      c === 33 ||
      c === 58 ||
      c === 64 ||
      c === 124
    ) {
      return false;
    }
    // GFM `www.` autolink (case-insensitive).
    if (
      (c === 119 || c === 87) &&
      i + 3 < len &&
      (source.charCodeAt(i + 1) === 119 || source.charCodeAt(i + 1) === 87) &&
      (source.charCodeAt(i + 2) === 119 || source.charCodeAt(i + 2) === 87) &&
      source.charCodeAt(i + 3) === 46
    ) {
      return false;
    }
  }
  return firstNonSpace !== -1;
}

export function markdownBlocks(source: string): Token[] {
  if (!source) return [];
  if (isPlainSingleParagraph(source)) {
    return [
      {
        type: "paragraph",
        raw: source,
        text: source,
        tokens: [{ type: "text", raw: source, text: source, escaped: false }],
      } as Token,
    ];
  }
  try {
    return lexer(source, sharedEstimateLexerOptions).filter((token) => token.type !== "space");
  } catch {
    return [{ type: "text", raw: source, text: source } as Token];
  }
}

export function visibleRowRange(
  rowCount: number,
  scrollTop: number,
  viewportHeight: number,
  estimate = 96,
  overscan = 8,
) {
  const first = Math.max(0, Math.floor(scrollTop / estimate) - overscan);
  const last = Math.min(rowCount, Math.ceil((scrollTop + viewportHeight) / estimate) + overscan);
  return { first, last };
}

/// Room under the edited-files card (styles.css `.acpmux-edited` margin-bottom).
const EDITED_CARD_BELOW = 6;
/// The edited-files card's height for `files` diff files and `plain` diffless edits (`.acpmux-edited`): one 64px
/// row, and once opened the stacked diffs (EditedFilesCard.css `.acpmux-edited-stack`): a file's 32px name plus
/// about six lines, a plain edit's 36px line, at most 60% of `viewport`. The drawn height replaces it once measured.
export function editedCardHeight(files: number, plain = 0, open = false, viewport = 800): number {
  if (!open || files + plain === 0) return 64;
  return 64 + Math.min(files * (32 + 6 * 18) + plain * 36, Math.round(viewport * 0.6));
}

/// How diffless edits list in the edited-files card: each path named once (toolPaths.ts), and one "Unknown file"
/// entry per call naming none. A Write with unknown old contents (`contentsUnknown`) lists its diff's path the same
/// way. `failed`: only failed calls named it. Never the tool input itself. Paths match by `pathKey`; an entry
/// carries the canonical path when there is one.
export function plainEditLabels(items: readonly AcpmuxActivity[]): PlainEditLabel[] {
  const out: PlainEditLabel[] = [];
  const at = new Map<string, number>();
  items.forEach((item, index) => {
    // An edit awaiting permission has changed nothing yet.
    const tool = item.tool;
    if (!tool || tool.status === "pending") return;
    const diffs = tool.diffs ?? [];
    const failed = tool.status === "failed";
    const mark = failed ? { failed: true as const } : {};
    const files = diffs.length
      ? diffs.filter(contentsUnknown)
      : editedPaths(tool).map((path) => ({
          path,
          canonical: toolCanonical(tool, path),
        }));
    if (!diffs.length && !files.length) out.push({ key: `unknown-${tool.id}-${index}`, ...mark });
    for (const file of files) {
      const key = pathKey(file);
      const listed = at.get(key);
      const entry = {
        key: `path-${key}`,
        path: file.path,
        ...(file.canonical ? { canonical: file.canonical } : {}),
      };
      if (listed === undefined) {
        at.set(key, out.length);
        out.push({ ...entry, ...mark });
      } else if (!failed) out[listed] = entry;
    }
  });
  return out;
}

/// An edited-files card entry without counts (`plainEditLabels`): `key` is its React key.
export type PlainEditLabel = {
  key: string;
  path?: string;
  canonical?: string;
  failed?: true;
};

/// First-layout estimates for undrawn rows; a drawn row uses its drawn height. Each includes the row's bottom
/// padding (`.acpmux-row`: message gap for messages, 8px else; a turn's footer row closes with the turn gap).
/// Under a message row: the meta gap over its turn's footer (`.acpmux-row--before-footer`, which also drops the
/// 34px floor), else the message gap.
const messageBelow = (beforeFooter: boolean) => (beforeFooter ? META_GAP : MESSAGE_GAP);
/// A reply right over its turn's footer, or over the running turn's last-row line (`below`) that the
/// footer replaces when the turn ends: the reply keeps the one gap, so the end moves nothing. App.tsx
/// marks these rows `acpmux-row--before-footer`.
/// No reply draws its own action row (MessageActions.tsx ReplyActions): a turn has one, its footer,
/// whose Copy copies the whole turn (conversation/turnCopy.ts), as in Claude Code desktop (Leo,
/// 2026-10-31: "claude code doesn't have individual copy
/// pastable things for the entire thing, only the bottom. ironically we have literally the complete
/// opposite. so let's invert our behaviour"). Callers' height plumbing stays until ReplyActions goes.
export const hasReplyActions = (_row: AcpmuxRow, _next: AcpmuxRow | undefined) => false;
/// Whether a reply keeps the room its action row took on 2026-10-30 (meta gap, 24px line, message
/// gap: 36px under its text) though no row draws now. Leo, 2026-11-01: "i like this spacing kinda i prefer it to what we have now tho it's just
/// minor differences". Applies to every finished reply with text that something follows, as
/// `hasReplyActions` read it then; never over a turn's footer or while streaming. Inside an opened
/// "Worked for" (`settled`) only a `foldedReply` keeps it, so a turn's end moves nothing. App.tsx marks
/// `acpmux-row--reply-room` (conversation.css `--cv-reply-room`); the estimate counts it as action-row chrome.
export const keepsReplyRoom = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "assistant" &&
  next !== undefined &&
  !isBeforeFooter(row, next) &&
  row.streaming !== true &&
  (row.settled !== true || row.foldedReply === true) &&
  (row.text ?? "").trim().length > 0;
export const isBeforeFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "assistant" &&
  (next?.kind === "turnSummary" || ((next?.kind === WORKING || next?.kind === THINKING) && next.below === true));
/// A status row: one quiet line in the tool rows' column among the replies (tool run, background
/// task or subagent end, background turn, compaction, failover, unkeepable policy, paused agent pair,
/// session start, another agent's message or notice); an edited-files card is not one. Between two
/// replies it sits mid-gap, as in Claude Code desktop (Leo, 2026-10-30: "see how claude code has those centered tool calls /
/// id like more alignment too"): `statusEdge`.
export const isStatusRow = (row: AcpmuxRow | undefined) =>
  row !== undefined && (row.kind === "user" ? isIncomingLine(row.incoming?.kind) : isStatusKind(row));
/// `incoming` is read once per call here and in isLineRow: layoutConversation asks both of every
/// row, and rowLayoutLinearity.test.ts counts those reads.
const isIncomingLine = (kind: string | undefined) => kind === "message" || kind === "notice";
const isStatusKind = (row: AcpmuxRow) =>
  // A notice ("Forked from <chat>", a fork's start failing) is one quiet `.cv-tools` line (rows/NoticeRow.tsx),
  // flush under a footer and beside other lines. As a block it stood 24 from both neighbours (Lucas, 2026-11-28).
  row.kind === "notice" ||
  row.kind === "backgroundTask" ||
  row.kind === SUBAGENT_DONE ||
  row.kind === SUBAGENT_STARTED ||
  row.kind === "compaction" ||
  row.kind === "failover" ||
  row.kind === "policyUnenforced" ||
  row.kind === "agentPair" ||
  row.kind === BACKGROUND_TURN ||
  row.kind === TASK_LINE ||
  row.kind === MESSAGE_RUN ||
  (row.kind === "activity" && isToolRun(row));
/// A row drawn as an edited-files card (turnChanges/sessionRows.ts `isEditRow`): its own run, not
/// `foldRun` or a folded copy, with an edit that ran.
export function isEditCard(row: AcpmuxRow): boolean {
  if (row.kind !== "activity" || row.foldRun !== undefined || isFoldedCopy(row)) return false;
  for (const item of row.items ?? [])
    if ((item.tool?.kind === "edit" || item.tool?.kind === "fileChange") && item.tool.status !== "pending") return true;
  return false;
}
/// A tool run with at least one call, not an edited-files card (`isEditRow`): a thoughts-only run may
/// draw nothing, so it keeps its own spacing.
function isToolRun(row: AcpmuxRow): boolean {
  const card = row.foldRun === undefined && !isFoldedCopy(row);
  let tool = false;
  for (const item of visibleToolItems(row.items) ?? []) {
    if (!item.tool) continue;
    tool = true;
    if (card && (item.tool.kind === "edit" || item.tool.kind === "fileChange") && item.tool.status !== "pending")
      return false;
  }
  return tool;
}
/// A row's edge next to a status row, read from the next drawn row alone. Reply over status: its
/// action row is the room above the line (`before-status`), or the plain gap for a reply without one
/// (copy in an opened "Worked for", still streaming): `before-status-plain`. Status over reply: the
/// same room under the line (`before-reply`), or plain over a copy in an opened fold
/// (`before-reply-plain`). A status row takes it only between two replies; under a prompt it keeps
/// its own spacing, so `prev` is read for that side only. App.tsx marks `acpmux-row--<edge>`
/// (conversation.css `--cv-status-gap`, `--cv-status-gap-plain`).
export type StatusEdge = "before-status" | "before-status-plain" | "before-reply" | "before-reply-plain";
export const statusEdge = (
  row: AcpmuxRow,
  next: AcpmuxRow | undefined,
  prev: AcpmuxRow | undefined,
): StatusEdge | undefined =>
  row.kind === "assistant"
    ? // A reply that keeps its room (`keepsReplyRoom`) ends at that room.
      isStatusRow(next) && !isBeforeFooter(row, next) && !keepsReplyRoom(row, next)
      ? hasReplyActions(row, next)
        ? "before-status"
        : "before-status-plain"
      : undefined
    : next?.kind === "assistant" && prev?.kind === "assistant" && isStatusRow(row)
      ? // Same room as above the line, read from the same reply, so they match.
        hasReplyActions(prev, row)
        ? "before-reply"
        : "before-reply-plain"
      : undefined;
/// The room above and below a status row between two replies (conversation.css `--cv-status-gap`).
/// On the grid (grid.md 5.5) the block gap already centres it, so both add 0
/// (`--cv-status-gap`, `--cv-status-gap-plain`).
const STATUS_GAP = 0;
const STATUS_GAP_PLAIN = 0;
/// Estimate change for a row at a status edge, against its usual bottom.
function statusDelta(row: AcpmuxRow, edge: StatusEdge | undefined): number {
  if (edge === "before-status") return -MESSAGE_GAP;
  if (edge === "before-status-plain") return STATUS_GAP_PLAIN - TOOL_RUN_TOP - MESSAGE_GAP;
  if (edge === undefined) return 0;
  const gap = edge === "before-reply" ? STATUS_GAP : STATUS_GAP_PLAIN;
  // A tool run and a one-line row (another agent's line, a notice) both end at the run gap elsewhere.
  if (row.kind === "activity" || isLineRow(row)) return gap - TOOL_RUN_BOTTOM;
  return gap - MESSAGE_GAP;
}
/// Row kind of another agent's message waiting in the queue (conversation/queuedMessages.ts), until
/// acpmux starts it.
export const QUEUED_MESSAGE = "queuedMessage";
/// Row kind of the group of messages waiting for the agent (conversation/pendingMessages.ts).
export const PENDING_MESSAGES = "pendingMessages";
export const LANE_NOTICE_BATCH = "laneNoticeBatch";
/// Row kind of a run of one-line inter-agent message rows folded under one line
/// (conversation/messageRuns.ts, MessageRunLine.tsx).
export const MESSAGE_RUN = "messageRun";
/// What a message run's line says (conversation/messageRuns.ts): messages sent and received, other
/// calls (counted as a tool run), failures, whether one still runs, and the folded rows' ids (Find
/// and links open it for one).
export type AcpmuxMessageRun = {
  sent: number;
  received: number;
  work: AcpmuxActivity[];
  failed: number;
  running: boolean;
  rows: string[];
  /// Ids of received messages (each `msgId`, an inbox notice's prompt ids): laneNoticeBatches.ts never
  /// draws these again in a "Received N messages" row.
  messages?: string[];
  /// Phrase kinds in order of first appearance ("sent", "received", or a toolRunSummary.ts category):
  /// later phrases join the end, so none moves (`messageRunSummary`).
  order?: string[];
};
/// A one-line activity row on the tool rows' line: another agent's message, a task or inbox notice
/// (user rows, IncomingMessageCard.tsx, InboxNoticeCard.tsx), a report batch head
/// (LaneNoticeBatch.tsx), the waiting messages' head (PendingMessagesCard.tsx). App.tsx marks it
/// `acpmux-row--line` and joins it to adjacent step rows.
/// The row's frame: its `frame`, else its id (React key and entrance key).
export const rowFrameKey = (row: AcpmuxRow) => row.frame ?? row.id;

export const isLineRow = (row: AcpmuxRow) =>
  row.kind === LANE_NOTICE_BATCH ||
  row.kind === MESSAGE_RUN ||
  row.kind === PENDING_MESSAGES ||
  (row.kind === "user" && !row.received && isIncomingRunLine(row.incoming?.kind));
const isIncomingRunLine = (kind: string | undefined) => isIncomingLine(kind) || kind === "inbox";
/// A row that draws nothing: turn bookkeeping (conversation/turns.ts), a session start
/// (rows/SessionStartRow.tsx), or a run whose every call is hidden.
const drawsNothing = (row: AcpmuxRow) =>
  row.incoming?.kind === "hidden" || row.kind === "sessionStart" || hidesEveryCall(row);
// Edge styling skips zero-height overlays while layout carry keeps them in its row sequence. This
// separation preserves cold-open anchors and keeps footer, reply-room, status, and step edges stable.
const drawsNothingForEdges = (row: AcpmuxRow) =>
  drawsNothing(row) || row.kind === DATE || (row.kind === SINCE_DIVIDER && !row.since?.recap);
/// The row after `index` that draws something.
export function nextDrawnRow(rows: readonly AcpmuxRow[], index: number): AcpmuxRow | undefined {
  for (let next = index + 1; next < rows.length; next += 1) if (!drawsNothingForEdges(rows[next]!)) return rows[next];
  return undefined;
}
/// Rows a mounted row's frame props are read from (step joins, footer and status edges, reply room):
/// the drawn row above `index - 1` through the next drawn row under `index`. `last` is `rows.length`
/// when nothing follows, so an appended row changes the window too.
export function rowPropsWindow(rows: readonly AcpmuxRow[], index: number): { first: number; last: number } {
  let first = index - 2;
  while (first > 0 && drawsNothingForEdges(rows[first]!)) first -= 1;
  let last = index + 1;
  while (last < rows.length && drawsNothingForEdges(rows[last]!)) last += 1;
  return { first: Math.max(0, first), last };
}
/// The drawn row above `index` (`statusEdge` reads it).
export function prevDrawnRow(rows: readonly AcpmuxRow[], index: number): AcpmuxRow | undefined {
  for (let prev = index - 1; prev >= 0; prev -= 1) if (!drawsNothingForEdges(rows[prev]!)) return rows[prev];
  return undefined;
}
/// The chat's last footer ends at the message gap, not the turn gap: no band over the composer
/// (App.tsx `acpmux-row--last-footer`). So does a footer over another agent's line (message, notice,
/// started task's result), which belongs with the text above. `next` is the next drawn row.
export const isLastFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "turnSummary" &&
  (!next ||
    next.kind === PENDING_MESSAGES ||
    next.kind === LANE_NOTICE_BATCH ||
    ((next.kind === "user" || next.kind === QUEUED_MESSAGE) &&
      (next.received !== undefined ||
        next.incoming?.kind === "message" ||
        next.incoming?.kind === "notice" ||
        next.incoming?.kind === "inbox")));
/// The footer whose actions show at rest (App.tsx `acpmux-row--final-footer`): the last ended turn,
/// as ChatGPT's and Claude's last reply keep Copy visible, until the next prompt opens a turn.
/// Another agent's message, notice, recap or background line under it leaves it shown (Leo, 2026-11-04: "we don't have ... the thing always showing at hte bottom").
export function finalFooterId(rows: readonly AcpmuxRow[]): string | undefined {
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    // An empty footer (turns.ts isEmptyFooter) draws nothing at rest, so the answer above keeps its row.
    if (row.kind === "turnSummary" && !isBlankFooter(row)) return row.id;
    if (row.kind === "turnSummary") continue;
    // A later turn's own work (another agent's message, or no summary yet) or the person's prompt:
    // that turn's footer is the chat's last.
    if (row.lastTurn || isTurnWork(row)) return undefined;
    if (row.kind === "user" && !row.incoming && row.received === undefined) return undefined;
  }
  return undefined;
}
/// turns.ts isEmptyFooter, which this module cannot import.
const isBlankFooter = (row: AcpmuxRow) =>
  row.turnEndKept !== true &&
  !row.text &&
  !row.githubConnect &&
  ((row.recovered === true && (row.status === "failed" || row.status === "error")) ||
    (row.status !== "failed" && row.status !== "error" && !((row.turnCopy?.length ?? 0) > 0)));
const isTurnWork = (row: AcpmuxRow) =>
  row.kind === "assistant" ||
  row.kind === "activity" ||
  row.kind === WORKED ||
  row.kind === WORKING ||
  row.kind === THINKING;
/// A completed turn followed by more of this chat's assistant. Incoming agents are user rows, so a
/// user/agent change keeps the full turn gap. Checks only the next drawn row.
export const isContinuationFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "turnSummary" &&
  next !== undefined &&
  (next.kind === "assistant" ||
    next.kind === "activity" ||
    next.kind === WORKED ||
    next.kind === WORKING ||
    next.kind === THINKING);
/// What the next row changes about a row's height (`beforeFooter`, `keepsReplyRoom`), as one key.
const rowEdge = (row: AcpmuxRow, next: AcpmuxRow | undefined, prev: AcpmuxRow | undefined) => {
  const status = statusEdge(row, next, prev);
  if (isLiveStep(row, prev)) return LIVE_STEP_EDGE;
  const edge = status ? `${footerEdge(row, next) ?? ""}${STATUS_EDGE}${status}` : footerEdge(row, next);
  return keepsReplyRoom(row, next) ? `${edge ?? ""}${ACTIONS_EDGE}` : edge;
};
const STATUS_EDGE = "+";
const ACTIONS_EDGE = "+actions";
const footerEdge = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  isBeforeFooter(row, next)
    ? "footer"
    : isContinuationFooter(row, next)
      ? "continuation"
      : isLastFooter(row, next)
        ? "last"
        : row.lastTurn
          ? "last-turn"
          : undefined;

function fallbackRowHeight(
  row: AcpmuxRow,
  width: number,
  beforeFooter = false,
  lastTurn = false,
  actions = false,
  /// The chat the row is from; keys the lines the reader opened (transcriptDisclosureModel.ts).
  sessionId?: string,
): number {
  const finish = (height: number) =>
    height === 0 || !lastTurn
      ? height
      : height + TURN_GAP - (row.kind === "activity" || isLineRow(row) ? TOOL_RUN_BOTTOM : MESSAGE_GAP);
  const fallbackPerLine = Math.max(24, Math.floor(width / 8));
  let textLines = 1;
  let paragraphGaps = 0;
  const fallbackText = row.text;
  if (fallbackText && fallbackText.length > 0) {
    textLines = 0;
    let lineStart = 0;
    let sawContent = false;
    let blankRun = false;
    for (let i = 0; i <= fallbackText.length; i += 1) {
      if (i === fallbackText.length || fallbackText.charCodeAt(i) === 10) {
        const len = i - lineStart;
        if (len === 0) {
          // Blank line between paragraphs is a block gap (`blockGap()`), not a full text line;
          // trailing newlines draw nothing.
          if (sawContent) blankRun = true;
        } else {
          if (blankRun) {
            paragraphGaps += 1;
            blankRun = false;
          }
          sawContent = true;
          textLines += Math.max(1, Math.ceil(len / fallbackPerLine));
        }
        lineStart = i + 1;
      }
    }
    if (textLines === 0) textLines = 1;
  }
  if (row.kind === "activity") {
    const items = visibleToolItems(row.items) ?? [];
    // Successful discovery leaves no rendered steps; keep a mountable slot so Find can reveal the call
    // before ToolRows expands.
    if (row.items?.length && !items.length) return finish(toolRowHeight());
    // Edited-files card (conversation/EditedFilesCard.tsx, `editedCardHeight`), 6px under it; one file is
    // named in the head. Otherwise tool rows (`.cv-tools`: 2px above compact rows, small run gap), as a
    // copy in an open "Worked for" draws.
    const edits = items.filter((item) => item.tool?.kind === "edit" || item.tool?.kind === "fileChange");
    if (edits.length && row.foldRun === undefined && !isFoldedCopy(row)) {
      const files = new Set(
        edits.flatMap(
          (item) => item.tool?.diffs?.flatMap((diff) => (contentsUnknown(diff) ? [] : [pathKey(diff)])) ?? [],
        ),
      );
      const plain = plainEditLabels(edits).filter((entry) => !entry.path || !files.has(entry.canonical ?? entry.path));
      // One row until opened (EditedFilesCard.tsx, turnChanges/openStore.ts); opened, stacked diffs in a
      // box at most 60% of the view tall.
      const open = cardOpen(row.id);
      const viewport = typeof window === "undefined" ? undefined : window.innerHeight || undefined;
      return finish(EDITED_CARD_BELOW + editedCardHeight(files.size, plain.length, open, viewport));
    }
    // A folded run (Codex-style) that keeps an entry in sight (a message to another agent) draws its
    // stretches; otherwise one summary line, or its one call.
    if (row.foldRun && items.length) {
      const groups = toolGroups(items);
      // A run line open from the start (`runOpen`) or by the reader draws each stretch's line over its
      // steps. An edits group draws as a group even alone (toolGroups.ts), opening to diffs (`openEditsBody`).
      const editsGroup = editsEstimateOn() && groups.some((group) => group.type === "group" && group.kind === "edits");
      if (row.runOpen || groups.some(staysInSight) || isFoldedRun(items) || editsGroup)
        return finish(runPartTop(row) + TOOL_RUN_TOP + TOOL_RUN_BOTTOM + foldedRunSteps(row, groups, width, sessionId));
    }
    if (!items.length) return finish(runPartTop(row) + TOOL_RUN_TOP + TOOL_RUN_BOTTOM + toolRowHeight());
    // Any other row draws as ToolRows does (TurnRows.tsx): one node per group, so commands are one
    // "Ran N commands" group, open by default in its scroll box (`openRunBody`), not a line per call
    // (Leo, 2026-11-17: a gap under the row, and rows shifting when it was measured).
    return finish(
      runPartTop(row) +
        TOOL_RUN_TOP +
        TOOL_RUN_BOTTOM +
        foldedRunSteps(row, toolGroups(items), width, sessionId, row.live === true),
    );
  }
  // A subagent group: 48px line with 8px above, and when open a 48px line per subagent, the last with
  // 8px below (subagents/SubagentGroup.tsx).
  // An agent a shell call started (subagents/AgentRunCard.tsx): one collapsed line; reply and Raw are
  // measured once opened.
  if (isRunGroup(row)) return finish(cardHeight("working"));
  // Image/file-only prompts draw their attachment strip before the footer: reserve the fixed thumbnail
  // height so virtualization never overlaps the next row. A prompt whose parts give nothing to read
  // (bubbleParts.ts `attachmentOnlyPrompt`) draws the strip and no bubble (UserBubble.tsx).
  if (
    row.kind === "user" &&
    (!row.text?.trim() || attachmentOnlyPrompt(row)) &&
    (row.images?.length || row.retryAttachments?.length || row.inlineParts?.some((part) => part.kind !== "text"))
  ) {
    // A prompt whose parts are attachments alone draws the strip (UserBubble.tsx `inlineAttachmentOnly`),
    // each at its sent size, so a short wide video is not reserved 160px. One whose `images` exceed its
    // parts (`looseImages`) keeps the rows below.
    const recorded = attachmentOnlyPrompt(row) ? stripAttachments(row) : undefined;
    const recordedImages = recorded?.filter((part) => part.kind === "image").length ?? 0;
    if (recorded?.length && (row.images?.length ?? 0) <= recordedImages) {
      const bandWidth = USER_BUBBLE_SHARE * width + 2 * INLINE_ATTACHMENT_MARGIN.x;
      const band =
        attachmentBandHeight(row, recorded, bandWidth, new Map(), new Set()) +
        ATTACHMENT_BAND_BELOW -
        INLINE_ATTACHMENT_MARGIN.y;
      return finish(band + messageBelow(beforeFooter) + chromeHeight(row, actions));
    }
    // Thumbnail band (conversation.css .cv-user__images: flex-wrap in the 70% user column, 8px gap):
    // videos lead, then images, each at its sent size (UserBubble.tsx sentVideoSize, sentImageSize; 160px
    // square if unknown).
    const inlineParts = row.inlineParts ?? [];
    const videos = sentVideosOf(row);
    const imageSources = [
      row.images ?? [],
      inlineParts.filter((part) => part.kind === "image"),
      row.retryAttachments?.filter((part) => part.kind === "image") ?? [],
    ];
    const images = imageSources.reduce((most, one) => (one.length > most.length ? one : most), imageSources[0]!);
    const boxes = [
      ...videos.map((video) => sentVideoSize(video)),
      ...images.map((image) => sentImageSize(image as { width?: number; height?: number })),
    ];
    const column = width * USER_BUBBLE_SHARE;
    let bandHeight = 0;
    let rowWidth = 0;
    let rowHeight = 0;
    for (const box of boxes) {
      const shown = Math.min(box.width, column);
      const tall = (box.height * shown) / box.width;
      if (rowWidth > 0 && rowWidth + 8 + shown > column) {
        bandHeight += rowHeight + 8;
        rowWidth = 0;
        rowHeight = 0;
      }
      rowWidth += (rowWidth > 0 ? 8 : 0) + shown;
      rowHeight = Math.max(rowHeight, tall);
    }
    bandHeight += rowHeight;
    const otherAttachments = Math.max(
      0,
      Math.max(
        row.retryAttachments?.filter((part) => part.kind !== "image").length ?? 0,
        inlineParts.filter((part) => part.kind !== "text" && part.kind !== "image").length,
      ) - videos.length,
    );
    // The band plus its ATTACHMENT_BAND_BELOW margin, then each file chip.
    const attachmentHeight = (boxes.length ? bandHeight + ATTACHMENT_BAND_BELOW : 0) + otherAttachments * 36;
    // Its pending state is its footer's time slot (PromptDelivery.tsx), no line of its own, so the height
    // holds when the send lands.
    return finish(attachmentHeight + messageBelow(beforeFooter) + chromeHeight(row, actions));
  }
  if (row.kind === SUBAGENTS) return finish(56);
  // A workflow card (summary/WorkflowCard.css): head, metadata, latest line, progress bar and focus
  // line in a hairline box.
  if (row.kind === WORKFLOW_CARD) return finish(124);
  if (row.kind === SUBAGENT_ROW) return finish(row.status === "last" || row.status === "only" ? 56 : 48);
  // Empty child copy (blank while loading, one line after) is one body line.
  if (row.kind === SUBAGENT_EMPTY) return finish(metrics().lineHeight);
  // The 27px disclosure line, and the live status lines in its place.
  // As the last row, the running turn's line is the footer's slot (footerRow(), conversation.css
  // `.cv-worked.is-below`; transcriptGrid.ts MARK_FOOTER_SLOT), so the end-of-turn swap keeps its place.
  if ((row.kind === WORKING || row.kind === THINKING) && row.below) return finish(footerRow());
  // A finished work disclosure is one activity line, open or shut. Its estimate and MARK_STEP
  // use the 22px rhythm of the calls it reveals (transcript-spacing.md rule 3), plus the room around
  // its rule (conversation.css `.cv-worked.has-divider.is-toggle`). "Working for" keeps the
  // "Worked for" box (WorkingFor.tsx).
  if (row.kind === WORKED || row.kind === WORKING) return finish(toolRowHeight() + WORKED_GAP_PT * chromeScale);
  if (row.kind === WORKING || row.kind === THINKING) return finish(metaRow());
  // The date line takes no height (conversation/DateLine.tsx: it lies centered in the gap above
  // its turn, like SINCE_DIVIDER), so appearing or going never layout-shifts the transcript.
  if (row.kind === DATE) return finish(0);
  // A machine / Cloud handoff divider (`conversation/MovedDivider.tsx`): one 20px centered rule.
  if (row.kind === "moved") return finish(20);
  // A tagged ask's card (conversation/NextStepCard.tsx), the same waiting or answered
  // (permissions/cardHeight.ts `nextStepCardHeight`).
  if (row.kind === NEXT_STEP && row.nextStep) {
    const { ask, answer, superseded } = row.nextStep;
    return finish(nextStepCardHeight(ask, width, { answer, superseded }));
  }
  // A walkthrough strip (conversation/Walkthrough.tsx): 28px head; open, a 96px row of shots
  // over two 16px caption lines, 8px above and below.
  if (row.kind === WALKTHROUGH) return finish(8 + 28 + 8 + 96 + 6 + 32 + 8);
  // The render card: 36px head over the frame (until it reports a height), 8px below.
  if (row.kind === RENDER) return finish(36 + RENDER_FRAME_MIN_HEIGHT + 8);
  // Permission and question cards: own frames and content, at the grid padding.
  if (row.kind === "permission") return finish(permissionCardHeight(row.permission, width, chromeScale));
  // A suggested tasks card (offer/SuggestedTasks.tsx): 28px heading, ~84px per open task,
  // 30px per started one, 8px margins.
  if (row.kind === "sessionOffer" && row.offers) {
    const open = row.offers.filter((offer) => !offer.outcome).length;
    const started = row.offers.filter((offer) => offer.outcome === "accepted").length;
    return finish(8 + 8 + 28 + open * 84 + started * 30);
  }
  // A turn's started chats (started/StartedSessionCard.tsx): one card, 1px edges, a 34px row each
  // (50px with a status line), 1px hairlines between, 8px row padding.
  if (row.kind === STARTED_SESSIONS && row.started)
    return finish(
      8 + 2 + row.started.reduce((sum, child) => sum + (hasStatusLine(child) ? 50 : 34), 0) + (row.started.length - 1),
    );
  // A plan's builds (planBuild/PlanBuildCard.tsx): every column reserves its lines, so one height per width.
  if (row.kind === PLAN_BUILD_KIND && row.planBuild) return finish(planBuildHeight(row.planBuild, width));
  // A finished turn's task lines (conversation/TaskLine.tsx): one tool row each.
  if (row.kind === TASK_LINE && row.tasks) return finish(row.tasks.length * toolRowHeight());
  // A paused agent pair: sentence over the held count and Resume; resumed, one line.
  if (row.kind === "agentPair") return finish(row.agentPair?.resumed ? 37 : 37 + 24);
  // A recap's heading and bullets; the unread divider supplies its own heading.
  if (row.kind === "recap")
    return finish(recapHeight(row.recap?.text ?? "", width, metrics().lineHeight, currentLanguage()));
  // The unread line takes no height (conversation/SinceDivider.tsx: it overlays the gap it
  // marks); only its recap does.
  if (row.kind === SINCE_DIVIDER)
    return finish(
      row.since?.recap ? recapHeight(row.since.recap.text, width, metrics().lineHeight, currentLanguage(), false) : 0,
    );
  // A memory offer (conversation/MemoryOfferCard.tsx): file line, a 24px diff line per open fact
  // plus the heading's, Accept all under two or more, 1px edges, 8px row margins; settled, one 24px note.
  if (row.kind === MEMORY_OFFER && row.memory) {
    const card = memoryCardState(row.memory);
    if (card.settled) return finish(8 + 24);
    return finish(
      8 +
        2 +
        16 +
        24 +
        (card.pending + (card.heading ? 1 : 0)) * 24 +
        (card.pending > 1 ? 32 : 0) +
        (card.error ? 22 : 0),
    );
  }
  // A preset approval card (conversation/PresetApprovalCard.tsx): open, 8px padding around the
  // question, description, starts and warning (20px lines, English lengths), an error line, and a
  // 32px button foot, 1px edges, 8px row margins; closed, one 24px note.
  if (row.kind === PRESET_APPROVAL && row.presetApproval) {
    const { ask, outcome, error } = row.presetApproval;
    if (outcome) return finish(8 + 24);
    const perLine = Math.max(120, width - 40) / 7.5;
    const lines = (chars: number) => (chars > 0 ? Math.max(1, Math.ceil(chars / perLine)) : 0);
    const starts = [ask.harness, ask.model, ask.effort, ask.policy, ask.host].join(" ").length;
    // English words around the values: the question, what it starts, the warning.
    const text = lines(ask.preset.length + 40) + lines(ask.description?.length ?? 0) + lines(starts + 24) + lines(98);
    return finish(8 + 2 + 16 + text * 20 + 4 + (error ? 28 : 0) + 32);
  }
  // A session start draws nothing (rows/SessionStartRow.tsx).
  if (row.kind === "sessionStart") return finish(0);
  // A turn's footer: one line of buttons (the stack gives the gaps). An empty footer (only hover
  // controls, conversation/turns.ts isEmptyFooter) adds no line. A Connect GitHub card
  // (conversation/GitHubConnectCard.tsx) adds its line and button above.
  if (row.kind === "turnSummary")
    return finish(
      isEmptyFooter(row) ? Math.max(metaRow(), TURN_GAP) : footerRow() + (row.githubConnect ? GITHUB_CONNECT_CARD : 0),
    );
  // A finished subagent's line: the chat's reply is its own message, never under it
  // (direct.ts `settleReaction`).
  if (row.kind === SUBAGENT_DONE || row.kind === SUBAGENT_STARTED) return finish(toolRowHeight());
  if (
    row.kind === "notice" ||
    row.kind === "backgroundTask" ||
    row.kind === "compaction" ||
    row.kind === "failover" ||
    row.kind === "policyUnenforced" ||
    row.kind === "typing" ||
    row.kind === BACKGROUND_TURN
  )
    // A standalone note is one `.cv-tools` grid line (conversation.css), no frame.
    return finish(toolRowHeight());
  return finish(
    messageBelow(beforeFooter) +
      chromeHeight(row, actions) +
      textLines * metrics().lineHeight +
      paragraphGaps * blockGap(),
  );
}

/// A link target the page opens: absolute http and https only (replyHref.ts).
export { appHref, linkHref, safeHref };

/// The text `renderInline` (conversation/Markdown.tsx) draws for `tokens`, as the estimator
/// measures it. Inline code is 12px monospace (conversation.css), no wider than the prose
/// font's digits, so each code character measures as "0" and a code space as "0" plus a space
/// (keeps the line break).
export function measuredText(tokens: Token[] | undefined, fallback: string): string {
  if (!tokens?.length) return fallback;
  return tokens
    .map((token) => {
      if (token.type === "codespan") return (token as Tokens.Codespan).text.replace(/\S/g, "0").replace(/ /g, "0 ");
      if (token.type === "link" && !linkHref((token as Tokens.Link).href)) return (token as Tokens.Link).text;
      if ("tokens" in token) return measuredText(token.tokens, "text" in token ? token.text : (token.raw ?? ""));
      return token.raw ?? ("text" in token ? token.text : "");
    })
    .join("");
}

/// The prepared text cache is per row, keyed by text revision and measuring font. A streamed
/// tail never returns to earlier text, so revisions the last measure didn't use are dead: the
/// cache keeps the used ones plus this many of the most recent (a font or look flipping back).
/// The old max(64, 4 x blocks) held whole prepared blocks in every row of every chat and grew
/// the shared renderer's heap until it stopped answering input (cmux#45888).
export const PREPARED_CACHE_SPARE = 4;

/// Rows whose prepared text (PreparedRow) the transcript keeps, most recently measured: rows
/// around the view, the live ones every pass measures, and a short tail. A chat of any length
/// holds this many (cmuxterm-hq goals/chats-flat-at-any-length.md); one entry per row ever
/// measured was most of a long chat's heap, which V8's memory reducer kept collecting while idle.
/// An evicted row is lexed and prepared again when measured; a new width keeps its last height
/// while away from the view (layoutConversation `near`).
export const PREPARED_ROWS = 256;

/// `id`'s prepared text, made most recent, or a new empty entry. A Map's first key is the least
/// recently measured. A pass trims to PREPARED_ROWS at its end (trimPreparedRows), so rows cached
/// at its start survive it; within it the oldest goes only past twice that, bounding a pass that
/// measures every row.
function preparedRow(cache: Map<string, PreparedRow>, id: string): PreparedRow {
  let entry = cache.get(id);
  if (entry) cache.delete(id);
  else
    entry = {
      text: "",
      blocks: [],
      closedBlocks: [],
      closedEnd: 0,
      lexedLength: 0,
      prepared: new Map(),
    };
  cache.set(id, entry);
  if (cache.size > 2 * PREPARED_ROWS) {
    const oldest = cache.keys().next().value;
    if (oldest !== undefined) cache.delete(oldest);
  }
  return entry;
}

/// Drops the least recently measured rows' prepared text past PREPARED_ROWS.
function trimPreparedRows(cache: Map<string, PreparedRow>): void {
  if (cache.size <= PREPARED_ROWS) return;
  for (const id of cache.keys()) {
    cache.delete(id);
    if (cache.size <= PREPARED_ROWS) break;
  }
}

function trimPreparedCache(
  prepared: Map<string, PreparedText | null>,
  used: ReadonlySet<string>,
  /// The closed blocks' prepared texts, measured once (`closedHeight`) and kept as used.
  kept?: ReadonlySet<string>,
): void {
  const limit = used.size + (kept?.size ?? 0) + PREPARED_CACHE_SPARE;
  if (prepared.size <= limit) return;
  for (const key of prepared.keys()) {
    if (prepared.size <= limit) break;
    if (!used.has(key) && !kept?.has(key)) prepared.delete(key);
  }
}

/// The sum of `entry`'s closed block heights in a column `width` wide: the blocks measured before
/// at the same width and metrics count as they did, and only the ones that closed since measure.
// perf-hot: 1ms/delta agent-chat-stream-reveal
function closedBlocksHeight(entry: PreparedRow, width: number): { height: number; used: Set<string> } {
  const closed = entry.closedBlocks;
  const { lineHeight, blockCodeSize, codeLineHeight, codeCharWidth } = metrics();
  // proseFont: a reply measures in the reply face (measuringReply), other rows in the chat's.
  const key = `${width}\n${proseFont()}\n${lineHeight}\n${blockCodeSize}\n${codeLineHeight}\n${codeCharWidth}`;
  let kept = entry.closedHeight;
  // Closed blocks only grow by appending; if dropped (text not a continuation), their objects are
  // new, so the last measured one moved.
  if (!kept || kept.key !== key || kept.count > closed.length || (kept.count && closed[kept.count - 1] !== kept.last))
    kept = { key, count: 0, last: undefined, height: 0, used: new Set() };
  let height = kept.height;
  entry.measuredBlocks = closed.length - kept.count;
  for (let index = kept.count; index < closed.length; index += 1)
    height += blockHeight(closed[index]!, width, entry.prepared, kept.used, true, index === 0);
  entry.closedHeight = { key, count: closed.length, last: closed.at(-1), height, used: kept.used };
  return entry.closedHeight;
}

function textHeight(
  text: string,
  width: number,
  prepared: Map<string, PreparedText | null>,
  used?: Set<string>,
  /// Line height when not the prose's (a folded note's 20px lines).
  lineHeight = metrics().lineHeight,
): number {
  const measureFont = proseFont();
  // Keyed by font too: a new chat font re-measures.
  const key = `${measureFont}\n${text}`;
  used?.add(key);
  let measured = prepared.get(key);
  if (measured === undefined) {
    measured = { text };
    notePreparedText(text.length);
  }
  // Refresh recency on every hit: live block revisions stay, older streaming tails get evicted by trimPreparedCache.
  prepared.delete(key);
  prepared.set(key, measured);
  const charWidth = FALLBACK_CHAR_WIDTH * (metrics().lineHeight / 21);
  const perLine = Math.max(12, Math.floor(Math.max(1, width) / Math.max(4, charWidth)));
  let lines = 0;
  let start = 0;
  for (let i = 0; i <= text.length; i += 1) {
    if (i === text.length || text.charCodeAt(i) === 10) {
      const len = i - start;
      lines += Math.max(1, Math.ceil(len / perLine));
      start = i + 1;
    }
  }
  return lines * lineHeight;
}

/// Each item's blocks at the list's indent; nested lists, code blocks, quotes, tables and
/// multi-paragraph items use their own block estimates instead of flattening into prose.
function listHeight(
  list: Tokens.List,
  width: number,
  prepared: Map<string, PreparedText | null>,
  used?: Set<string>,
): number {
  const inner = Math.max(80, width - LIST_INDENT);
  const gap = blockGap();
  // `.cv-list` stacks items with the inner gap (conversation.css), scaled per pass.
  const itemGaps = Math.max(0, list.items.length - 1) * gap;
  return (
    itemGaps +
    list.items.reduce((sum, item) => {
      const parts = item.tokens.filter((token) => token.type !== "space");
      let itemHeight = 0;
      if (parts.length === 0) {
        itemHeight = item.text ? textHeight(item.text, inner, prepared, used) : 0;
      } else {
        itemHeight = Math.max(0, parts.length - 1) * gap;
        for (let i = 0; i < parts.length; i += 1) {
          itemHeight += blockHeight(parts[i]!, inner, prepared, used, false, i === 0);
        }
      }
      // An empty or still-streaming item still draws its bullet's line.
      return sum + Math.max(metrics().lineHeight, itemHeight);
    }, 0)
  );
}

/** A fenced code card's estimated height at column `width`, without its outer margin. */
export function codeCardHeight(text: string, info: string | undefined, width: number): number {
  // marked keeps the fence's whole info string; the card reads only its first word (Markdown.tsx),
  // so `text title="tree"` draws unlabeled.
  const lang = info?.trim().split(/\s/, 1)[0];
  const lines = text.split("\n");
  const { codeCharWidth, codeLineHeight, blockCodeSize } = metrics();
  const unlabeled = isUnlabeledLang(lang);
  const diagram = isDiagram(text, lang);
  const room = width - CODE_TEXT_INSET;
  const reserve = unlabeled ? codeCornerReserve(diagram) : 0;
  const scrolls = lines.some((line, index) => line.length * codeCharWidth + (index ? 0 : reserve) > room);
  const chrome = unlabeled ? UNLABELED_CODE_CHROME : CODE_CHROME;
  const lineHeight = diagram ? blockCodeSize * DIAGRAM_LINE_RATIO : codeLineHeight;
  return chrome + lines.length * lineHeight + (scrolls ? SCROLLBAR_HEIGHT : 0);
}

/// Heading height following `conversation.css` (`.cv-h1`..`.cv-h4`). Direct children of `.cv-md`
/// have `margin-block: 0` (`.cv-md > :is(..., .cv-h, ...)`, spaced by `.cv-md` flex gap); headings
/// nested inside blockquotes or list items retain their vertical margins (omitting top margin when `first`).
function headingHeight(
  block: Tokens.Heading,
  width: number,
  prepared: Map<string, PreparedText | null>,
  used: Set<string> | undefined,
  inMd: boolean,
  first: boolean,
): number {
  const { lineHeight } = metrics();
  const baseFont = lineHeight / 1.625;
  const depth = Math.min(block.depth ?? 4, 4);
  const scale = depth === 1 ? 1.5 : depth === 2 ? 1.25 : depth === 3 ? 1.125 : 1;
  const headingLine =
    depth === 1 ? baseFont * 2 : depth === 2 ? baseFont * (24 / 14) : depth === 3 ? baseFont * (22 / 14) : lineHeight;
  const marginTop = inMd || first ? 0 : depth === 1 ? 20 : depth === 2 ? 15 : depth === 3 ? 15 : 16;
  const marginBottom = inMd ? 0 : depth === 1 ? 12 : depth === 2 ? 3.5 : depth === 3 ? 5 : 4;
  const text = measuredText(block.tokens, block.text);
  return textHeight(text, Math.max(80, width / scale), prepared, used, headingLine) + marginTop + marginBottom;
}

/// Table height accounting for wrapped cells across columns (`.cv-table td` wraps long prose in
/// Gemini/Antigravity summaries instead of staying on one 40px line).
function tableHeight(table: Tokens.Table, width: number): number {
  const { lineHeight } = metrics();
  const cols = Math.max(1, table.header?.length ?? 1);
  const colWidth = Math.max(60, width / cols - 20);
  const charWidth = FALLBACK_CHAR_WIDTH * (lineHeight / 21);
  const perLine = Math.max(8, Math.floor(colWidth / Math.max(4, charWidth)));
  const rowHeight = (cells: readonly Tokens.TableCell[]) => {
    let maxLines = 1;
    for (let c = 0; c < cells.length; c += 1) {
      const cell = cells[c]!;
      const text = measuredText(cell.tokens, cell.text);
      let lines = 0;
      let start = 0;
      for (let i = 0; i <= text.length; i += 1) {
        if (i === text.length || text.charCodeAt(i) === 10) {
          lines += Math.max(1, Math.ceil((i - start) / perLine));
          start = i + 1;
        }
      }
      if (lines > maxLines) maxLines = lines;
    }
    return maxLines <= 1 ? TABLE_ROW_HEIGHT : maxLines * lineHeight + 18;
  };
  let total = table.header ? rowHeight(table.header) : TABLE_ROW_HEIGHT;
  for (let r = 0; r < table.rows.length; r += 1) {
    total += rowHeight(table.rows[r]!);
  }
  return total;
}

function blockHeight(
  block: Token,
  width: number,
  prepared: Map<string, PreparedText | null>,
  used?: Set<string>,
  inMd = true,
  first = false,
): number {
  switch (block.type) {
    case "list":
      return listHeight(block as Tokens.List, width, prepared, used);
    case "blockquote": {
      const quote = block as Tokens.Blockquote;
      const inner = Math.max(80, width - QUOTE_INDENT);
      const children = quote.tokens?.filter((token) => token.type !== "space");
      if (children && children.length > 0) {
        const gap = blockGap();
        let total = 0;
        for (let i = 0; i < children.length; i += 1) {
          const child = children[i]!;
          const next = i + 1 < children.length ? children[i + 1] : undefined;
          total += blockHeight(child, inner, prepared, used, false, i === 0);
          // `.cv-quote > .cv-p` sets `margin-block: 0` (consecutive paragraphs sit flush).
          if (next && !(child.type === "paragraph" && next.type === "paragraph")) {
            total += gap;
          }
        }
        return total;
      }
      return textHeight(quote.text, inner, prepared, used);
    }
    case "hr":
      return 2;
    case "code":
      return codeCardHeight((block as Tokens.Code).text, (block as Tokens.Code).lang, width);
    case "table":
      return tableHeight(block as Tokens.Table, width);
    case "heading":
      return headingHeight(block as Tokens.Heading, width, prepared, used, inMd, first);
    case "paragraph":
    case "text":
      return textHeight(
        measuredText("tokens" in block ? block.tokens : undefined, (block as Tokens.Text).text),
        width,
        prepared,
        used,
      );
    // Anything else is estimated as its source; the drawn height replaces it once mounted.
    default:
      return textHeight(block.raw, width, prepared, used);
  }
}

function prefixMatches(text: string, previous: string, length: number): boolean {
  if (length === 0) return true;
  if (text.length < length || previous.length < length) return false;
  if (text.charCodeAt(length - 1) !== previous.charCodeAt(length - 1)) return false;
  if (text.length >= previous.length && text.startsWith(previous)) return true;
  for (let i = 0; i < length; i += 1) {
    if (text.charCodeAt(i) !== previous.charCodeAt(i)) return false;
  }
  return true;
}

/// Lexes `text` into `entry`, reusing blocks before the last safe boundary when `text` grew.
function lexIncrementally(entry: PreparedRow, text: string): void {
  if (!prefixMatches(text, entry.text, entry.closedEnd)) {
    entry.closedBlocks = [];
    entry.blocks = [];
    entry.closedEnd = 0;
  }
  entry.lexedLength = 0;
  const boundary = lastBlockBoundary(text, entry.closedEnd);
  if (boundary > entry.closedEnd) {
    const chunk = text.slice(entry.closedEnd, boundary);
    const added = markdownBlocks(chunk);
    const closedBefore = entry.closedBlocks.length;
    entry.blocks.length = closedBefore;
    for (let i = 0; i < added.length; i += 1) {
      const token = added[i]!;
      entry.closedBlocks.push(token);
      entry.blocks.push(token);
    }
    entry.lexedLength += chunk.length;
    entry.closedEnd = boundary;
  }
  const tail = entry.closedEnd === 0 ? text : text.slice(entry.closedEnd);
  entry.lexedLength += tail.length;
  const tailBlocks = markdownBlocks(tail);
  entry.blocks.length = entry.closedBlocks.length;
  for (let i = 0; i < tailBlocks.length; i += 1) entry.blocks.push(tailBlocks[i]!);
  entry.text = text;
}

/// An activity row whose items are all thoughts that draw no row once done (thoughts.ts
/// `isQuietThought`, after `mergeThoughts`). The live turn's latest step may still stream, so it
/// is never one. Such a row draws no element (App.tsx ToolActivityRow), so its article is empty
/// and takes no room (conversation.css).
export const onlyQuietThoughts = (row: AcpmuxRow) =>
  row.kind === "activity" &&
  !row.live &&
  (row.items?.length ?? 0) > 0 &&
  mergeThoughts(row.items!).every((item) => isThought(item) && isQuietThought(item));

/**
 * UserBubble renders this narrow class as literal spans. The fast path is conservative: anything
 * whose Markdown meaning could differ from its source stays on the parser-backed estimator until
 * the DOM measures it. Every marker promptMarkdown.ts looks for (`$` too) is excluded, so a row
 * PromptText sends to Markdown never lands here.
 */
const PLAIN_MARKDOWN_CHARS = "\\`*_~<>[]{}#|&/$";

function isPlainUserPrompt(text: string): boolean {
  return (
    text.length > 0 &&
    text.trim() === text &&
    !/[\r\n\t]/.test(text) &&
    !PLAIN_MARKDOWN_CHARS.split("").some((character) => text.includes(character)) &&
    !/^- *(?:- *){2,}$/.test(text) &&
    !/^(?:[-+*]\s|\d+[.)]\s|!\s?)/.test(text)
  );
}

function measuredRowHeight(
  row: AcpmuxRow,
  width: number,
  cache: Map<string, PreparedRow>,
  beforeFooter = false,
  lastTurn = false,
  sessionId?: string,
  continuation = false,
  /// Whether a reply keeps its action row's room (`keepsReplyRoom`).
  actions = false,
): number {
  const finish = (height: number) =>
    height === 0 || !lastTurn
      ? height
      : height + TURN_GAP - (row.kind === "activity" || isLineRow(row) ? TOOL_RUN_BOTTOM : MESSAGE_GAP);
  // A task's result is one 26px line, however long its prompt (offer/SuggestedTasks.tsx).
  if (row.received) return finish(metaRow());
  // A prompt sent with response annotations draws its words alone, under the annotations' chip.
  if (row.kind === "user" && row.text && parseAnnotatedPrompt(row.text)) {
    const words = withoutAnnotationsRow(row);
    return (
      measuredRowHeight(words, width, cache, beforeFooter, lastTurn, sessionId, continuation, actions) +
      annotationChipRow()
    );
  }
  // A turn's footer carries its answer's text for Copy (conversation/turns.ts); it draws one line.
  if (row.kind === "turnSummary") {
    if (isOverlayFooter(row)) return 0;
    return footerRow();
  }
  // A message run's line (conversation/messageRuns.ts); its open rows are rows of their own.
  if (row.kind === MESSAGE_RUN) return finish(lineRow());
  // A task notification from another agent is one tool row line (conversation/IncomingMessageCard.tsx)
  // in the lineRow frame.
  // Waiting messages as one group (conversation/PendingMessagesCard.tsx): one-line head; opened,
  // each sender's 22px head, then each message as its own row, 24px in, less the row frame the
  // group has once.
  if (row.kind === LANE_NOTICE_BATCH && row.laneNoticeBatch) {
    // Shut, a waiting inbox batch's head shows senders under its count (stacked look); a
    // delivered one names them only on hover (LaneNoticeBatch.tsx `received`).
    if (!messageOpened(sessionId, row.id)) {
      const waiting = row.laneNoticeBatch.rows.some(
        (member) => member.kind === "queuedMessage" || member.steer === "waiting",
      );
      return finish(lineRow() + messagePreviewLine(row.laneNoticeBatch.kind === "inbox" && waiting));
    }
    const head = finish(lineRow());
    // An inbox batch's messages use its own columns, no indent (LaneNoticeBatch.css).
    const inner = row.laneNoticeBatch.kind === "inbox" ? width : width - 24;
    return (
      head +
      row.laneNoticeBatch.rows.reduce(
        (height, member) =>
          height + measuredRowHeight(member, Math.max(80, inner), cache, false, false, sessionId) - LINE_FRAME,
        0,
      )
    );
  }
  if (row.kind === PENDING_MESSAGES && row.pendingMessages) {
    // One waiting message draws as its own line, no group head (PendingMessagesCard.tsx).
    const shown = row.pendingMessages.displayRows ?? row.pendingMessages.rows;
    if (shown.length === 1 && shown[0]!.incoming?.kind === "message")
      return measuredRowHeight(shown[0]!, width, cache, beforeFooter, lastTurn, sessionId);
    // Shut, the head shows senders under the count (stacked look).
    if (!messageOpened(sessionId, row.id)) return finish(lineRow() + messagePreviewLine(true));
    const head = finish(lineRow());
    const senders = new Set<string>();
    let height = head;
    for (const member of row.pendingMessages.displayRows ?? row.pendingMessages.rows) {
      const from =
        member.incoming?.kind === "message"
          ? (member.incoming.message.sessionId ?? member.incoming.message.name)
          : member.id;
      if (!row.pendingMessages.flat && member.kind !== LANE_NOTICE_BATCH && !senders.has(from)) {
        senders.add(from);
        height += toolRowHeight();
      }
      // A Stop-held queued message's lead note sits above its received line; keep the group estimate
      // in sync with `.cv-received__queued-head`'s 18px line.
      const heldLead = member.queuedMessage?.lead && member.queuedMessage.heldByStop ? 18 : 0;
      height +=
        heldLead + measuredRowHeight(member, Math.max(80, width - 24), cache, false, false, sessionId) - LINE_FRAME;
    }
    return height;
  }
  if (row.incoming?.kind === "message") {
    // A message of only "." draws nothing (visibleMessage.ts isBareAgentText).
    if (isVisiblyEmptyMessage(row)) return finish(0);
    // One lineRow() line; one the person opened (incomingOpened.ts) adds a panel (2px above, 4px
    // below, 8px padding, 24px in from the icon column, 10px padding across): the whole text
    // (conversation/IncomingMessageCard.tsx), images' 128px, Details' 24px line.
    const line = lineRow();
    // Shut, the first line sits under the sender (stacked look); a tool's notice keeps its title
    // on the line (IncomingMessageCard.tsx).
    // A preview-only inbox thread's line (rows/MessageRow.tsx `inboxThread`) keeps its open state
    // under inboxNotice.ts `inboxThreadKey`, which the digest's head opens too.
    const openKey = row.inboxThread ? inboxThreadKey(row.id, row.inboxThread.threadId) : row.id;
    // Its card is always under it, shut or open (inboxThreadCard).
    if (row.inboxThread) {
      const read = threadRead(sessionId, openKey, readForIds(row.inboxThread.promptIds)) ?? undefined;
      return finish(
        line + inboxThreadCard(sessionId, openKey, read, row.incoming.message.text, width, row.inboxThread.newest),
      );
    }
    const message = row.incoming.message;
    // The `card` look's message row (conversation/receivedLook.ts; not a tool's notice or lane
    // report): its card is under the line even shut, text cut to CLAMPED_LINES with Show more.
    const card = receivedLook() === "card" && !message.notice && !laneNotice(message);
    const opened = messageOpened(sessionId, openKey);
    if (!opened && !card) return finish(line + messagePreviewLine(!message.notice));
    const { lineHeight } = metrics();
    const text = message.text;
    if (receivedPrepared.size > 256) receivedPrepared.clear();
    // A title-only notice opens to its title (agentNotice.ts `openedNoticeText`).
    const shown = text || (message.notice?.title ?? "");
    const whole = shown ? textHeight(shown, Math.max(80, width - 44), receivedPrepared) : lineHeight;
    const cut = card && whole > CLAMPED_LINES * lineHeight + 1;
    const lines = cut && !opened ? CLAMPED_LINES * lineHeight : whole;
    // Opened: Details' 24px line, and the sent-from line (SentFromLine.tsx) on a row over it.
    const details = (opened && message.raw.trim() !== text ? 24 : 0) + (opened && row.sentFrom ? toolRowHeight() : 0);
    return finish(line + 2 + 4 + 16 + lines + (cut ? CLAMP_MORE_HEIGHT : 0) + (row.images?.length ? 128 : 0) + details);
  }
  if (row.incoming?.kind === "notice") return finish(lineRow());
  if (row.incoming?.kind === "inbox") {
    // acpmux's inbox notice (conversation/InboxNoticeCard.tsx): a received line per thread, under
    // the group's line when the group look holds two or more, each with its card (inboxThreadCard).
    const { threads } = row.incoming.notice;
    const line = toolRowHeight();
    // The group's head is a tool row (MessageGroupHead.tsx) on the lineRow line.
    const head = toolRowHeight();
    const grouped = threads.length > 1 && foldsThreads(inboxNoticeLook());
    if (grouped && !messageOpened(sessionId, row.id))
      return finish(head + LINE_FRAME + messagePreviewLine(inboxNoticeLook() !== "group-count"));
    let height = (grouped ? head : 0) + (threads.length > 1 && inboxNoticeLook() === "card" ? 6 : 0);
    for (const thread of threads) {
      const key = inboxThreadKey(row.id, thread.threadId);
      // A tool's notice shut is one compact line (noticeRowLook.ts), no card.
      if (thread.notice && noticeRowLook() !== "off" && !messageOpened(sessionId, key)) {
        height += line + messagePreviewLine(true);
        continue;
      }
      const messages = thread.messages?.length
        ? thread.messages
        : (threadRead(sessionId, key, readForIds(thread.promptIds)) ?? undefined);
      height +=
        line + inboxThreadCard(sessionId, key, messages, thread.preview, width - (grouped ? 24 : 0), thread.newest);
    }
    return finish(height + LINE_FRAME);
  }
  // Empty or zero-width message text has no article; attachments and incoming cards returned
  // above stay visible via `isVisiblyEmptyMessage`.
  if (isVisiblyEmptyMessage(row)) return finish(0);
  // A turn start that draws nothing: bookkeeping only (conversation/turns.ts).
  if (row.incoming?.kind === "hidden") return finish(0);
  // A finished step of only quiet thoughts draws nothing (conversation/ThoughtRow.tsx).
  if (onlyQuietThoughts(row)) return finish(0);
  // A notice is one `.cv-tools` line (rows/NoticeRow.tsx), never Markdown; long text wraps on 20px lines.
  if (row.kind === "notice") return finish(noticeHeight(row.text ?? "", width));
  if (!row.text) return fallbackRowHeight(row, width, beforeFooter, lastTurn, actions, sessionId);
  // An attachment-only prompt draws its strip and no bubble (UserBubble.tsx `inlineAttachmentOnly`), so its text is not measured as a bubble.
  if (row.kind === "user" && row.from !== "chief" && !chiefEnvelope(row.text) && attachmentOnlyPrompt(row))
    return fallbackRowHeight(row, width, beforeFooter, lastTurn, actions);
  const entry = preparedRow(cache, row.id);
  const pasted = row.kind === "user" && Boolean(row.pasted?.length);
  // Whether the reader opened the prompt's fold (PromptText.tsx `prompt:${rowId}`); open, a paste draws whole.
  // The bubble draws under no chat's disclosure provider (rows/MessageRow.tsx): its fold is on the shared key.
  const promptOpen = row.kind === "user" && disclosureOpen(undefined, `prompt:${row.id}`);
  // A huge prompt opens collapsed to its first lines (conversation/PromptText.tsx): height is those lines plus Show more, never a lex of megabytes.
  // A prompt in parts is huge by its typed parts alone (a paste is a chip).
  if (
    row.kind === "user" &&
    !pasted &&
    row.from !== "chief" &&
    isHugePrompt(row.text) &&
    (!row.inlineParts || hasHugeTypedPart(row.inlineParts)) &&
    !chiefEnvelope(row.text)
  ) {
    const height =
      messageBelow(beforeFooter) +
      chromeHeight(row, actions) +
      collapsedPromptHeight(Number.POSITIVE_INFINITY, metrics().lineHeight);
    return finish(beforeFooter ? height : Math.max(34, height));
  }
  // A prompt drawn in parts' order (conversation/InlinePromptContent.tsx) measures what the bubble draws, not its recorded text: a text file's body is behind its chip.
  // The pane's attachment view decides which attachments draw above the bubble (UserBubble.tsx).
  const layout =
    row.kind === "user" && row.inlineParts && row.from !== "chief" && !chiefEnvelope(row.text)
      ? bubbleLayout(row, composerSettingsSnapshot().attachmentView)
      : undefined;
  const inline = layout?.parts;
  const plainUser =
    row.kind === "user" &&
    !inline &&
    !pasted &&
    !row.images?.length &&
    !row.retryAttachments?.length &&
    !row.from &&
    !chiefEnvelope(row.text) &&
    isPlainUserPrompt(row.text);
  const contentWidth = Math.max(80, row.kind === "user" ? userBubbleShare() * width - userBubbleSides() : width);
  const picks = row.kind === "user" && !inline && !pasted && !plainUser ? sentUIPickSegments(row.text) : undefined;
  const usedPrepared = new Set<string>();
  let keptPrepared: Set<string> | undefined;
  // A long prompt shut on its fold draws its first lines and Show more (collapsedPromptHeight), so if its head is past the fold, only the head is lexed and measured.
  // Measured whole, a draft of thousands of lines laid out every line in the send's task, delaying the composer's collapse (Leo, 2026-11-22: "The fucsking collapsing of the composer / it takes too long").
  // A head not past the fold (very wide bubble) measures the whole text.
  const foldLimit = COLLAPSED_PROMPT_LINES * metrics().lineHeight + 1;
  const shutLong =
    row.kind === "user" &&
    !promptOpen &&
    row.from !== "chief" &&
    !chiefEnvelope(row.text) &&
    row.text.length > HUGE_PROMPT_HEAD_CHARS;
  let contentHeight: number;
  if (plainUser) {
    // UserBubble -> PromptText draws literal spans, so no Markdown tokens are prepared.
    const plainWidth = contentWidth;
    const { measureFont, lineHeight } = metrics();
    const plainKey = `${measureFont}\n${lineHeight}\n${plainWidth}\n${row.text}`;
    if (entry.plainHeight?.key === plainKey) contentHeight = entry.plainHeight.height;
    else {
      const head = shutLong
        ? textHeight(promptHead(row.text, HUGE_PROMPT_HEAD_CHARS), plainWidth, entry.prepared, usedPrepared)
        : 0;
      contentHeight = head > foldLimit ? head : textHeight(row.text, plainWidth, entry.prepared, usedPrepared);
      entry.plainHeight = { key: plainKey, height: contentHeight };
    }
  } else {
    // The text lexed: a shut long prompt's head first (`shutLong`).
    let lexed = shutLong ? promptHead(row.text, HUGE_PROMPT_HEAD_CHARS) : row.text;
    if (!inline && !pasted && !picks && (entry.text !== lexed || entry.lexedLength === 0)) {
      lexIncrementally(entry, lexed);
    }
    if (inline) {
      contentHeight = inlinePromptHeight(row, inline, contentWidth, entry.prepared, usedPrepared);
    } else if (picks) {
      // Inspector picks draw as chips (conversation/SentUIPick.tsx) with the surrounding text; never the report's fenced lines.
      contentHeight = pickedPromptHeight(picks, contentWidth, entry.prepared, usedPrepared);
    } else if (pasted) {
      // Pasted blocks: one body of typed text and the person's pastes; another agent's paste sits apart under "Pasted from" (conversation/PromptText.tsx). A huge part draws collapsed to its head, so only the head is measured.
      const { lineHeight } = metrics();
      contentHeight = 0;
      for (const part of recordedBody(row.text, row.pasted!, experimentArm(sentPasteJoin)))
        contentHeight +=
          (part.kind === "paste" ? PASTE_FROM_HEIGHT : 0) +
          Math.max(
            lineHeight,
            textHeight(
              (part.kind === "paste" && !promptOpen) || isHugePrompt(part.text)
                ? promptHead(part.text, HUGE_PROMPT_HEAD_CHARS)
                : part.text,
              contentWidth,
              entry.prepared,
              usedPrepared,
            ),
          );
    } else {
      if (entry.blocks.length === 0) return fallbackRowHeight(row, width, beforeFooter, lastTurn, actions);
      // `entry.blocks` is closed blocks plus the tail's (lexIncrementally): closed ones are measured once (closedBlocksHeight), the tail every time.
      const blocksHeight = () => {
        const closed = closedBlocksHeight(entry, contentWidth);
        keptPrepared = closed.used;
        let height = (entry.blocks.length - 1) * blockGap() + closed.height;
        for (let index = entry.closedBlocks.length; index < entry.blocks.length; index += 1)
          height += blockHeight(entry.blocks[index]!, contentWidth, entry.prepared, usedPrepared, true, index === 0);
        entry.measuredBlocks! += entry.blocks.length - entry.closedBlocks.length;
        return height;
      };
      contentHeight = blocksHeight();
      if (lexed !== row.text && contentHeight <= foldLimit) {
        lexIncrementally(entry, (lexed = row.text));
        contentHeight = blocksHeight();
      }
    }
  }
  // A stream changes only its tail block: keep prepared entries for unchanged blocks and trim stale revisions once per row, not per token. `usedPrepared` includes list items, which can far outnumber blocks.
  trimPreparedCache(entry.prepared, usedPrepared, keptPrepared);
  // A long prompt opens collapsed to its first lines over Show more (conversation/UserBubble.tsx); a Chief's draws its own bubble (ChiefPromptBubble.tsx). One the reader opened (`prompt:` disclosure) draws whole with Show less.
  if (row.kind === "user" && row.from !== "chief" && !chiefEnvelope(row.text))
    contentHeight = promptOpen
      ? contentHeight + (contentHeight > COLLAPSED_PROMPT_LINES * metrics().lineHeight + 1 ? PROMPT_MORE_HEIGHT : 0)
      : collapsedPromptHeight(contentHeight, metrics().lineHeight);
  // The band's tiles span the bubble's column (conversation.css `.cv-user__inline-strip`: 70% plus tile side margins), with a gap to the bubble.
  const bandWidth = USER_BUBBLE_SHARE * width + 2 * INLINE_ATTACHMENT_MARGIN.x;
  const band = layout?.band.length
    ? attachmentBandHeight(row, layout.band, bandWidth, entry.prepared, usedPrepared) +
      ATTACHMENT_BAND_BELOW -
      INLINE_ATTACHMENT_MARGIN.y
    : 0;
  // A strip prompt with nothing to read beside its attachments draws no bubble (UserBubble.tsx).
  if (layout && !layout.parts.some((part) => part.kind !== "text" || part.text.trim()))
    return finish(messageBelow(beforeFooter) + chromeHeight(row, actions) - userBubblePadding() + band);
  const height = messageBelow(beforeFooter) + chromeHeight(row, actions) + band + contentHeight;
  return finish(height);
}

/// Gap from a prompt's attachments to its bubble (conversation.css --cv-user-attachment-gap): the legacy image band's margin, and the strip's with tiles' 2px margin.
export const ATTACHMENT_BAND_BELOW = 6;
/// A sent attachment in bubble text (`.cv-user__inline-image`, `.cv-user__inline-file`): inline block, 4px from neighbors, 2px above and below.
export const INLINE_ATTACHMENT_MARGIN = { x: 4, y: 2 };
/// A sent file chip (composerAttachments.css `.acpmux-file-chip`): 32px tall, max 340px wide, 8px each side of a 16px glyph, name and size 6px apart.
export const INLINE_FILE_CHIP = {
  height: 32,
  maxWidth: 340,
  side: 8,
  glyph: 16,
  gap: 6,
};
/// An inspector pick chip in a sent message (composerAttachments.css `.cv-user__chip`): its own block, two control rows tall, 4px above and below. Closed only; an opened one is measured.
export const SENT_UI_PICK_CHIP = { height: 48, marginY: 4 };
const SENT_UI_PICK_BOX = SENT_UI_PICK_CHIP.height + 2 * SENT_UI_PICK_CHIP.marginY;

/// One line of `text` (no line break) laid from `x` in a line `width` wide, as the bubble's `pre-wrap` flows (`.cv-user__inline-content`): whether it starts a new line (first word doesn't fit), how many more lines it ends after, and the width its last line takes.
function flowRun(
  text: string,
  width: number,
  x: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): { wraps: boolean; breaks: number; end: number } {
  const font = proseFont();
  const key = `lines\n${font}\n${text}`;
  used.add(key);
  if (!prepared.has(key)) prepared.set(key, { text });
  const charWidth = FALLBACK_CHAR_WIDTH * (metrics().lineHeight / 21);
  const word = text.match(/^\s*\S*/)![0].length * charWidth;
  const wraps = x > 0 && x + word > width;
  const total = (wraps ? 0 : x) + text.length * charWidth;
  const breaks = Math.max(0, Math.ceil(total / Math.max(1, width)) - 1);
  return { wraps, breaks, end: total - breaks * Math.max(1, width) };
}

/// A text's width on one line (a file chip's name).
function lineWidth(text: string, prepared: PreparedRow["prepared"], used: Set<string>): number {
  const font = proseFont();
  const key = `lines\n${font}\n${text}`;
  used.add(key);
  if (!prepared.has(key)) prepared.set(key, { text });
  return text.length * FALLBACK_CHAR_WIDTH * (metrics().lineHeight / 21);
}

/// A prompt drawn in parts' order (InlinePromptContent.tsx), laid out as its CSS flows (`.cv-user__inline-content`, `pre-wrap`): one body of lines with attachments as inline blocks, each line as tall as its tallest; Markdown parts and another agent's "Pasted from" paste are blocks. A huge part is only its head; a text file is its chip alone. `parts` are bubbleParts.ts `bubbleParts`.
/// A sent attachment's box with margins (`.cv-user__inline-image`, `.cv-user__inline-file`) in a line `width` wide: image thumbnail at its own size (UserBubble.tsx `sentImageSize`), video tile, file chip as wide as name and size.
function attachmentBox(
  part: Exclude<PromptContentPart, { kind: "text" }>,
  videos: ReturnType<typeof sentVideosOf>,
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): { width: number; height: number } {
  const { x: marginX, y: marginY } = INLINE_ATTACHMENT_MARGIN;
  const thumbnail = (size: { width: number; height: number }) => {
    // `max-width: calc(100% - 8px)`: a narrow bubble scales it down whole.
    const shown = Math.min(size.width, Math.max(1, width - 2 * marginX));
    return {
      width: shown + 2 * marginX,
      height: (size.height * shown) / size.width + 2 * marginY,
    };
  };
  if (part.kind === "image") return thumbnail(sentImageSize(part));
  const video = part.kind === "file" ? sentVideoOf(part, videos) : undefined;
  // A video's tile: its own shape, same rule (UserBubble.tsx `sentVideoSize`).
  if (video) return thumbnail(sentVideoSize(video));
  // An image sent as its file's link draws as a sent image of unknown size (UserBubble.tsx `SentLinkedImage`) until read.
  if (linkedImagePath(part)) return thumbnail(sentImageSize({}));
  const chip = INLINE_FILE_CHIP;
  // The Transcript Work Log's chip says "added to context" instead of the size (PromptFile).
  const size = experimentSwitchOn("transcriptWorkLog")
    ? translate("worklog.addedToContext")
    : part.name.endsWith("/")
      ? undefined
      : fileSizeLabel(shownFileSize(part), "en");
  const content =
    2 * chip.side +
    chip.glyph +
    chip.gap +
    lineWidth(part.name, prepared, used) +
    (size ? chip.gap + lineWidth(size, prepared, used) : 0);
  return {
    width: Math.min(chip.maxWidth, content) + 2 * marginX,
    height: chip.height + 2 * marginY,
  };
}

/// The attachment row above a prompt's bubble (UserBubble.tsx `.cv-user__inline-strip`, a wrapping `.cv-user__files` flex row, 4px gap): each attachment's box, in a row `width` wide.
const ATTACHMENT_BAND_GAP = 4;
function attachmentBandHeight(
  row: AcpmuxRow,
  parts: readonly Exclude<PromptContentPart, { kind: "text" }>[],
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): number {
  const videos = sentVideosOf(row);
  let height = 0;
  let line = 0;
  let x = 0;
  for (const part of parts) {
    const box = attachmentBox(part, videos, width, prepared, used);
    if (x > 0 && x + ATTACHMENT_BAND_GAP + box.width > width) {
      height += line + ATTACHMENT_BAND_GAP;
      line = 0;
      x = 0;
    }
    x += (x > 0 ? ATTACHMENT_BAND_GAP : 0) + box.width;
    line = Math.max(line, box.height);
  }
  return height + line;
}

function inlinePromptHeight(
  row: AcpmuxRow,
  parts: readonly PromptContentPart[],
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): number {
  const { lineHeight } = metrics();
  const videos = sentVideosOf(row);
  let height = 0;
  // The open line: width taken and height, 0 while none is open.
  let x = 0;
  let line = 0;
  const close = () => {
    height += line;
    line = 0;
    x = 0;
  };
  const attachment = (box: { width: number; height: number }) => {
    if (line > 0 && x > 0 && x + box.width > width) close();
    x += box.width;
    line = Math.max(line, lineHeight, box.height);
  };
  const text = (value: string) =>
    value.split("\n").forEach((run, index) => {
      // A line break ends the line, an empty one included.
      if (index > 0) {
        line = Math.max(line, lineHeight);
        close();
      }
      if (!run) return;
      const flow = flowRun(run, width, x, prepared, used);
      if (flow.wraps) close();
      line = Math.max(line, lineHeight);
      if (flow.breaks > 0) {
        height += line + (flow.breaks - 1) * lineHeight;
        line = lineHeight;
      }
      x = flow.end;
    });
  const block = (blockHeight: number) => {
    close();
    height += blockHeight;
  };
  const measure = (value: string) => Math.max(lineHeight, textHeight(value, width, prepared, used));
  const body = drawnBody(parts, experimentArm(sentPasteJoin));
  body.forEach((part, index) => {
    // Adjacent text parts read as the recorded text does, with a newline between.
    if (index > 0 && part.kind === "text" && body[index - 1]!.kind === "text") text("\n");
    if (part.kind === "text") {
      const huge = ("huge" in part && part.huge === true) || isHugePrompt(part.text);
      // PromptText.tsx PromptTyped: plain text is a line span; Markdown is blocks.
      if (huge) text(isHugePrompt(part.text) ? promptHead(part.text, HUGE_PROMPT_HEAD_CHARS) : part.text);
      else if (isPromptMarkdown(part.text)) block(measure(part.text));
      else text(part.text);
    } else if (part.kind === "pasted" && part.text) {
      block(PASTE_FROM_HEIGHT + measure(promptHead(part.text, HUGE_PROMPT_HEAD_CHARS)));
    } else if (part.kind === "file" && !part.uri && part.text && sentUIPick(part.text)) {
      // An inspector pick in the text: its chip, its own block (InlinePromptContent.tsx).
      block(SENT_UI_PICK_BOX);
    } else {
      attachment(attachmentBox(part, videos, width, prepared, used));
    }
  });
  close();
  return height;
}

/// A legacy prompt with inspector picks (`sentUIPickSegments`), as PromptText.tsx PromptTyped draws it: text segments as lines, each pick a chip.
function pickedPromptHeight(
  segments: readonly SentPromptSegment[],
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): number {
  const { lineHeight } = metrics();
  let height = 0;
  for (const segment of segments)
    height +=
      segment.kind === "pick"
        ? SENT_UI_PICK_BOX
        : Math.max(
            lineHeight,
            textHeight(
              isHugePrompt(segment.text) ? promptHead(segment.text, HUGE_PROMPT_HEAD_CHARS) : segment.text,
              width,
              prepared,
              used,
            ),
          );
  return height;
}

/// A row's estimated height at a width, kept by the row object: rows are immutable, so a long chat measures only changed rows.
/// The row's edge is kept too: a reply's height changes when its turn's footer arrives, a footer's when a prompt follows.
/// `scale` is the Interface Size (gridScale) measured at. `open` is the row's state signature (conversation/rowOpenState.ts): an estimate taken with something open is not reused once closed, or vice versa.
/// `width`/`height` are the newest measure; `older` holds earlier widths, newest first, up to ROW_HEIGHT_WIDTHS in all, so a dragged divider finds heights again. They share the newest's edge, scale and open state (`withHeight` drops them when one changes).
export type RowHeights = WeakMap<AcpmuxRow, RowHeight>;
export interface RowHeight {
  width: number;
  height: number;
  edge?: string;
  scale?: number;
  open?: string;
  older?: readonly { width: number; height: number }[];
}
/// How many widths a row's estimated height is kept at (`RowHeight.older`).
export const ROW_HEIGHT_WIDTHS = 4;
/// The row's kept height at `width`, if measured there at this edge and scale.
function heightAt(
  kept: RowHeight | undefined,
  width: number,
  edge: string | undefined,
  scale: number,
): number | undefined {
  if (!kept || kept.edge !== edge || (kept.scale ?? 1) !== scale) return undefined;
  if (kept.width === width) return kept.height;
  return kept.older?.find((entry) => entry.width === width)?.height;
}
/// The row's entry with `height` at `width` as newest; other widths stay while edge, scale and open state do.
function withHeight(
  kept: RowHeight | undefined,
  width: number,
  height: number,
  edge: string | undefined,
  scale: number,
  open: string | undefined,
): RowHeight {
  if (!kept || kept.edge !== edge || (kept.scale ?? 1) !== scale || (kept.open ?? "") !== (open ?? ""))
    return { width, height, edge, scale, open };
  if (kept.width === width) return { ...kept, height };
  const older = [{ width: kept.width, height: kept.height }];
  for (const entry of kept.older ?? [])
    if (entry.width !== width && older.length < ROW_HEIGHT_WIDTHS - 1) older.push(entry);
  return { width, height, edge, scale, open, older };
}

/// A footer with nothing to show at rest (turns.ts isEmptyFooter) lays hover controls over the gap and takes no height. A reply's footer is its own row: ChatGPT's 32 line of buttons, 8 under the reply (transcriptGrid.ts `MARK_FOOTER_ROW`; Leo, 2026-11-02: "didn't i always say we can do it
/// like chatgpt").
export const isOverlayFooter = (row: AcpmuxRow) => row.kind === "turnSummary" && isEmptyFooter(row);

type LayoutArrays = { gaps: Float64Array; marks: Uint8Array; tops: Float64Array; heights: Float64Array };

/// New arrays of `length` rows holding `previous`'s first `start` rows.
function freshLayoutArrays(previous: ConversationLayout | undefined, start: number, length: number): LayoutArrays {
  const arrays = {
    gaps: new Float64Array(length),
    marks: new Uint8Array(length),
    tops: new Float64Array(length),
    heights: new Float64Array(length),
  };
  if (previous && start > 0) copyLayoutRows(arrays, previous, 0, start);
  return arrays;
}

function copyLayoutRows(into: LayoutArrays, from: ConversationLayout, begin: number, end: number): void {
  if (end <= begin) return;
  if (from.gaps) into.gaps.set(from.gaps.subarray(begin, end), begin);
  else into.gaps.fill(0, begin, end);
  if (from.marks) into.marks.set(from.marks.subarray(begin, end), begin);
  else into.marks.fill(0, begin, end);
  into.tops.set(from.tops.subarray(begin, end), begin);
  into.heights.set(from.heights.subarray(begin, end), begin);
}

/// Layout array sets kept before overwriting the oldest. The transcript reads the newest estimate and its last committed placement (`hold`), which reads an older one, so three leave one to write.
const LAYOUT_BUFFER_SETS = 3;

/// A transcript's layout arrays, reused across layouts (chat-instant-under-load.md piece 4). Allocating four row-count arrays per streamed token was about 128 KB of garbage a token in a 4,000-row chat. Now capacity grows by doubling and a layout writes into the set written longest ago, copying only rows changed since.
export class LayoutBuffers {
  private sets: { arrays?: LayoutArrays; generation: number; unchanged: number }[] = Array.from(
    { length: LAYOUT_BUFFER_SETS },
    () => ({ generation: -1, unchanged: 0 }),
  );
  private generation = 0;
  private last: { layout?: ConversationLayout; set: number } = { set: -1 };
  private pending?: { set: number; from: number };
  private held?: ArrayBufferLike;
  /// What the next layout may take from the last one unvisited (conversation/layoutCarry.ts).
  readonly carry = new LayoutCarry();

  // perf-hot: O(changed rows) per streamed token chat-100k-flat
  take(previous: ConversationLayout | undefined, start: number, length: number): LayoutArrays {
    // The set written longest ago that neither the last nor the held layout reads.
    let index = -1;
    for (let at = 0; at < this.sets.length; at += 1) {
      const each = this.sets[at]!;
      if (at === this.last.set || (this.held !== undefined && each.arrays?.gaps.buffer === this.held)) continue;
      if (index < 0 || each.generation < this.sets[index]!.generation) index = at;
    }
    const set = this.sets[index]!;
    let arrays = set.arrays;
    const lineal = previous !== undefined && previous === this.last.layout;
    if (!arrays || arrays.tops.length < length) {
      const capacity = Math.max(length, (arrays?.tops.length ?? 0) * 2, 64);
      arrays = {
        gaps: new Float64Array(capacity),
        marks: new Uint8Array(capacity),
        tops: new Float64Array(capacity),
        heights: new Float64Array(capacity),
      };
      set.arrays = arrays;
      set.generation = -1;
    }
    // Rows this set already holds as `previous` does: those before the first row any layout changed since this set was written. The rest are copied from `previous`.
    const agree = lineal && set.generation >= 0 ? Math.min(start, set.unchanged) : 0;
    if (previous && start > agree) copyLayoutRows(arrays, previous, agree, start);
    // Rows a layout leaves alone (no gap) read 0, as in new arrays.
    arrays.gaps.fill(0, start, length);
    // Until `wrote`, the set holds no whole layout (a throwing layout leaves it so).
    set.generation = -1;
    this.pending = { set: index, from: lineal ? start : 0 };
    return {
      gaps: arrays.gaps.subarray(0, length),
      marks: arrays.marks.subarray(0, length),
      tops: arrays.tops.subarray(0, length),
      heights: arrays.heights.subarray(0, length),
    };
  }

  /// The layout kept past the next estimates (last committed placement, VirtualTranscript previousLayout). A placement reads its estimate's arrays (placedFromEstimate, geometry), and several estimates can precede a commit (a send during a running call), so `take` never writes the set it reads.
  hold(layout: { gaps?: Float64Array } | null): void {
    this.held = layout?.gaps?.buffer;
  }

  /// Records the layout `take`'s arrays went into.
  wrote(layout: ConversationLayout): void {
    const pending = this.pending;
    if (!pending) return;
    this.pending = undefined;
    // Each set needs only the prefix it still shares with this layout, even if a placement holds its arrays through thousands of estimates.
    for (const set of this.sets) set.unchanged = Math.min(set.unchanged, pending.from);
    const written = this.sets[pending.set]!;
    written.unchanged = layout.tops.length;
    written.generation = this.generation;
    this.generation += 1;
    this.last = { layout, set: pending.set };
  }
}

type LayoutTailMeta = {
  readonly rowCount: number;
  readonly lastDrawnIndex: number;
  readonly prevDrawnOfLastIndex: number;
  readonly lastContentIndex: number;
  readonly beforeLastContentIndex: number;
  readonly hasFooterAfter: boolean;
  readonly drawnTracked: boolean;
};

/// Bounded per-layout tail indices keyed weakly by `ConversationLayout` (GC'd with the layout).
/// Turns incremental tail-delta setup (`drawn`, `prevDrawn`, `previousContent`, `beforeContent`,
/// and `footerAfter`) from repeated backward scans over hidden/zero-height runs into O(1) lookups.
const layoutTailMeta = new WeakMap<ConversationLayout, LayoutTailMeta>();
const layoutOpenRevs = new WeakMap<ConversationLayout, number>();

/** DOM-free row geometry; only visible rows paint React elements. */
export function layoutConversation(
  rows: readonly AcpmuxRow[],
  width: number,
  cache = new Map<string, PreparedRow>(),
  measureOverride?: (row: AcpmuxRow, width: number) => number | undefined,
  known?: RowHeights,
  /// The last layout at this width: rows (by object) the new rows start with keep their places; only rows after the first change are placed again.
  previous?: { rows: readonly AcpmuxRow[]; layout: ConversationLayout },
  /// The chat the rows are from; keys the messages the person opened (incomingOpened.ts).
  sessionId?: string,
  /// A live resize (divider drag): the last layout at another width and the rows around view `[from, to)`. Only those are measured at `width`; other same-object rows keep their height until the resize settles and a full layout runs, so a drag frame costs the rows in view (Leo, 2026-11-11: "the dragging
  /// responsiveness is slow for agent chat but fast for browser hmmm").
  resizing?: {
    rows: readonly AcpmuxRow[];
    layout: ConversationLayout;
    from: number;
    to: number;
  },
  /// Rows around view `[from, to)`. Other rows whose prepared text the cache dropped (PREPARED_ROWS) and that were measured at another width, same scale and edge, keep that height (`known`) instead of being re-lexed: like Chromium's `content-visibility: auto` with `contain-intrinsic-size: auto`, the drawn height replaces it on mount.
  /// `all`: every row away from the view keeps its last height, prepared or not, so a new box width costs only rows near the view whatever the chat's length.
  near?: { from: number; to: number; all?: boolean },
  /// A cold open at the chat's end: rows within this many px of the end are measured; rows above with no known height take `fallbackRowHeight` (no text prepared). The layout is `rough`, and the transcript lays it out whole after first paint, so the first frame costs only mounted rows.
  roughAbove?: number,
  /// The transcript's own reusable arrays (LayoutBuffers); never shared between transcripts.
  buffers?: LayoutBuffers,
): ConversationLayout {
  const scale = gridScale();
  chromeScale = scale;
  lineRowPt = transcriptLineRow();
  chatView = transcriptViewOf(viewChat(sessionId));
  chatKeepThoughts = sessionKeepThoughts(sessionId);
  // Gaps also take the transcript look's density and row spacing (1 at cmux).
  const gapFactor = transcriptGapScale();
  const gapScale = scale * gapFactor;
  let start = 0;
  // Kept rows keep their gaps only at the scale they were placed at.
  const keeps =
    previous !== undefined &&
    (previous.layout.scale ?? 1) === scale &&
    (previous.layout.gapScale ?? 1) === gapFactor &&
    (previous.layout.keepThoughts === true) === chatKeepThoughts;
  const prevMeta = keeps ? layoutTailMeta.get(previous.layout) : undefined;
  const validPrevMeta =
    keeps && prevMeta !== undefined && prevMeta.rowCount === previous.rows.length ? prevMeta : undefined;
  let rawStart = 0;
  let rawDrawn = -1;
  let keptDrawnIndex = -1;
  let keptPrevDrawnIndex = -1;
  if (keeps) {
    // Other pane passes ask the same pair too: walk once, or skip where the rows' maker said how many it kept (prefixFlatMap.ts `noteKeptPrefix`).
    start = keptPrefix(previous.rows, rows);
    rawStart = start;
    // A row after the kept ones can change the last drawing kept row's height (footer after a reply, prompt after a footer, past rows that draw nothing): place it again.
    let drawn: number;
    if (validPrevMeta?.drawnTracked && start > validPrevMeta.lastDrawnIndex) {
      drawn = validPrevMeta.lastDrawnIndex;
    } else if (validPrevMeta?.drawnTracked && start === validPrevMeta.lastDrawnIndex) {
      drawn = validPrevMeta.prevDrawnOfLastIndex;
    } else {
      drawn = start - 1;
      while (drawn >= 0 && drawsNothingForEdges(rows[drawn]!)) drawn -= 1;
    }
    rawDrawn = drawn;
    let prevOfDrawnIndex = -1;
    if (drawn >= 0) {
      if (validPrevMeta?.drawnTracked && drawn === validPrevMeta.lastDrawnIndex) {
        prevOfDrawnIndex = validPrevMeta.prevDrawnOfLastIndex;
      } else {
        let p = drawn - 1;
        while (p >= 0 && drawsNothingForEdges(rows[p]!)) p -= 1;
        prevOfDrawnIndex = p;
      }
      const prevOfDrawn = prevOfDrawnIndex >= 0 ? rows[prevOfDrawnIndex] : undefined;
      // Rows in (drawn, start) all draw nothing for edges, so the next drawn row in `rows` starts at `start`.
      let nextAfterDrawn: AcpmuxRow | undefined;
      for (let i = start; i < rows.length; i += 1) {
        if (!drawsNothingForEdges(rows[i]!)) {
          nextAfterDrawn = rows[i];
          break;
        }
      }
      const prevNextAfterDrawn =
        validPrevMeta?.drawnTracked && drawn === validPrevMeta.lastDrawnIndex
          ? undefined
          : nextDrawnRow(previous.rows, drawn);
      if (
        rowEdge(rows[drawn]!, nextAfterDrawn, prevOfDrawn) !== rowEdge(rows[drawn]!, prevNextAfterDrawn, prevOfDrawn)
      ) {
        start = drawn;
        keptDrawnIndex = prevOfDrawnIndex;
        keptPrevDrawnIndex = -1;
      } else {
        keptDrawnIndex = drawn;
        keptPrevDrawnIndex = prevOfDrawnIndex;
      }
    }
  }
  // Rows before `start` keep the last layout's places. With `buffers`, arrays are reused and only changed entries copied: a delta to the last row writes O(1) and allocates nothing.
  // The rows this layout may take from the transcript's last one unvisited (layoutCarry.ts): at a new
  // width (`near.all`) or in a live resize's frame, each row away from the view that the last layout
  // placed at its one remembered height. The visit below could only answer that height again.
  const carry = buffers?.carry;
  const carryMatchesPrevious = keeps && carry !== undefined && previous.rows === carry.rows;
  const carryLimit = carry
    ? carry.begin(
        known,
        rows,
        sessionId,
        `${scale}|${gapFactor}|${chatKeepThoughts ? 1 : 0}|${pageLooks()}`,
        disclosureRevision(),
        drawsNothing,
        carryMatchesPrevious ? rawStart : undefined,
        carryMatchesPrevious ? rawDrawn : undefined,
      )
    : 0;
  const carried = carry?.at;
  const carryWindow = resizing ?? (near?.all ? near : undefined);
  const carryFrom =
    carry !== undefined &&
    carryLimit > 0 &&
    start === 0 &&
    carryWindow !== undefined &&
    carry.layout?.marks !== undefined &&
    (!resizing || (resizing.layout === carry.layout && resizing.rows === carry.rows))
      ? carry.layout
      : undefined;
  const carryRows = carry?.rows;
  if (carried && start > 0) {
    // Kept rows keep their record only from the layout it was made for. The last kept row that draws
    // has its edge checked above; a kept row after it that draws nothing has not.
    if (!(previous !== undefined && previous.layout === carry.layout && previous.rows === carry.rows))
      carried.fill(0, 0, start);
    else if (carryLimit < start) carried.fill(0, drawsNothing(rows[carryLimit]!) ? carryLimit : carryLimit + 1, start);
  }
  // The latest message is known for the layout rows are carried from, by the same rows.
  const messages = new MessagePlacement(rows, carryFrom ?? previous?.layout);
  const { gaps, marks, tops, heights } = buffers
    ? buffers.take(keeps ? previous.layout : undefined, start, rows.length)
    : freshLayoutArrays(keeps ? previous.layout : undefined, start, rows.length);
  let top = start > 0 ? tops[start - 1]! + heights[start - 1]! : 0;
  // Kept rows may hold a remembered height of their own.
  let remembered = start > 0 && previous?.layout.remembered === true;
  let previousContent: number;
  let beforeContent: number;
  if (validPrevMeta && start > validPrevMeta.lastContentIndex) {
    previousContent = validPrevMeta.lastContentIndex;
    beforeContent = validPrevMeta.beforeLastContentIndex;
  } else if (validPrevMeta && start === validPrevMeta.lastContentIndex) {
    previousContent = validPrevMeta.beforeLastContentIndex;
    beforeContent = previousContent - 1;
    while (beforeContent >= 0 && heights[beforeContent] === 0) beforeContent -= 1;
  } else {
    previousContent = start - 1;
    while (previousContent >= 0 && heights[previousContent] === 0) previousContent -= 1;
    beforeContent = previousContent - 1;
    while (beforeContent >= 0 && heights[beforeContent] === 0) beforeContent -= 1;
  }
  let hasFooterAfter = false;
  if (start > 0 && previousContent < start - 1) {
    if (validPrevMeta && previousContent === validPrevMeta.lastContentIndex) {
      if (!validPrevMeta.hasFooterAfter) {
        hasFooterAfter = false;
      } else if (start >= validPrevMeta.rowCount) {
        hasFooterAfter = true;
      } else {
        for (let i = start - 1; i > previousContent; i -= 1) {
          if (marks[i] === MARK_FOOTER) {
            hasFooterAfter = true;
            break;
          }
        }
      }
    } else {
      for (let i = start - 1; i > previousContent; i -= 1) {
        if (marks[i] === MARK_FOOTER) {
          hasFooterAfter = true;
          break;
        }
      }
    }
  }
  // Hidden bookkeeping can span many rows. Carry the next drawn row through the pass; searching per hidden row makes it quadratic.
  let nextDrawn = start;
  // The drawn row above the current one, carried for the same reason.
  let prevDrawn = keeps ? (keptDrawnIndex >= 0 ? rows[keptDrawnIndex] : undefined) : prevDrawnRow(rows, start);
  let lastDrawnIndex = keeps ? keptDrawnIndex : -1;
  let prevDrawnOfLastIndex = keeps ? keptPrevDrawnIndex : -1;
  let drawnTracked = true;
  // First row measured whole in a cold open (`roughAbove`); earlier rows are rough.
  let roughBefore = 0;
  let rough = false;
  if (roughAbove !== undefined && start === 0 && !resizing) {
    let below = 0;
    roughBefore = rows.length;
    while (roughBefore > 0 && below < roughAbove) {
      roughBefore -= 1;
      const row = rows[roughBefore]!;
      if (!drawsNothing(row)) below += fallbackRowHeight(row, width);
    }
  }
  // The last two rows with height above the current one in the layout rows are carried from: a carried
  // row's mark holds only under the same two.
  let carryContent = previousContent;
  let carryBefore = beforeContent;
  let carriedRows = 0;
  let afterCarried = false;
  // Older-page prepend suffix reuse: when `start === 0` (`keptPrefix === 0`), `keeps` holds (same
  // width, scale, gapScale), no live resize/rough pass is active, and `keptSuffix` reports a
  // retained tail of `previous.rows` with unchanged disclosure revision, we only lay out the
  // prepended prefix plus the 2-content-row join seam, then bulk-copy the retained suffix arrays
  // and shift their `tops` by a constant delta (O(prepended) instead of O(N_total)).
  let suffixDelta = 0;
  let suffixJoinMin = -1;
  let suffixContentSeen = 0;
  let suffixDrawnSeen = 0;
  let prevCarryAt: Float64Array | undefined;
  if (
    keeps &&
    start === 0 &&
    !resizing &&
    !near &&
    roughAbove === undefined &&
    previous!.layout.marks !== undefined &&
    previous!.layout.gaps !== undefined &&
    !previous!.layout.rough &&
    !previous!.layout.remembered
  ) {
    const suffixLen = keptSuffix(previous!.rows, rows);
    const delta = rows.length - previous!.rows.length;
    if (suffixLen > 4 && delta > 0) {
      const prevOpenRev = layoutOpenRevs.get(previous!.layout);
      if (prevOpenRev === disclosureRevision()) {
        suffixDelta = delta;
        suffixJoinMin = rows.length - suffixLen;
        if (carried && carry?.layout === previous!.layout && carry.rows === previous!.rows) {
          prevCarryAt = carried.slice(0, previous!.rows.length);
        }
      }
    }
  }
  for (let index = start; index < rows.length; index += 1) {
    if (
      suffixJoinMin >= 0 &&
      index >= suffixJoinMin &&
      suffixContentSeen >= 2 &&
      suffixDrawnSeen >= 1 &&
      !afterCarried
    ) {
      const prevIndex = index - suffixDelta;
      const prevLay = previous!.layout;
      const prevMarks = prevLay.marks!;
      const prevGaps = prevLay.gaps!;
      const prevHeights = prevLay.heights;
      const prevTops = prevLay.tops;
      const prevContentIdx = previousContent - suffixDelta;
      const prevBeforeIdx = beforeContent >= 0 ? beforeContent - suffixDelta : -1;
      if (
        prevContentIdx >= 0 &&
        rows[previousContent] === previous!.rows[prevContentIdx] &&
        marks[previousContent] === prevMarks[prevContentIdx] &&
        (beforeContent < 0 ||
          (prevBeforeIdx >= 0 &&
            rows[beforeContent] === previous!.rows[prevBeforeIdx] &&
            marks[beforeContent] === prevMarks[prevBeforeIdx]))
      ) {
        let seamMatches = true;
        let prevHasFooter = false;
        for (let k = prevContentIdx + 1; k < prevIndex; k += 1) {
          if (prevHeights[k]! > 0) {
            seamMatches = false;
            break;
          }
          if (prevMarks[k] === MARK_FOOTER) prevHasFooter = true;
        }
        if (seamMatches && prevHasFooter === hasFooterAfter) {
          const prevCount = previous!.rows.length;
          heights.set(prevHeights.subarray(prevIndex, prevCount), index);
          gaps.set(prevGaps.subarray(prevIndex, prevCount), index);
          marks.set(prevMarks.subarray(prevIndex, prevCount), index);
          if (carried) {
            if (prevCarryAt) carried.set(prevCarryAt.subarray(prevIndex, prevCount), index);
            else carried.fill(0, index, rows.length);
          }
          const topShift = top - (prevTops[prevIndex]! - prevGaps[prevIndex]!);
          for (let j = index; j < rows.length; j += 1) {
            tops[j] = prevTops[j - suffixDelta]! + topShift;
          }
          top = prevLay.totalHeight + topShift;
          carriedRows += rows.length - index;
          if (validPrevMeta) {
            if (validPrevMeta.lastContentIndex >= prevIndex) {
              previousContent = validPrevMeta.lastContentIndex + suffixDelta;
              beforeContent =
                validPrevMeta.beforeLastContentIndex >= 0 ? validPrevMeta.beforeLastContentIndex + suffixDelta : -1;
              hasFooterAfter = validPrevMeta.hasFooterAfter;
            }
            if (validPrevMeta.drawnTracked && validPrevMeta.lastDrawnIndex >= prevIndex) {
              lastDrawnIndex = validPrevMeta.lastDrawnIndex + suffixDelta;
              prevDrawnOfLastIndex =
                validPrevMeta.prevDrawnOfLastIndex >= 0 ? validPrevMeta.prevDrawnOfLastIndex + suffixDelta : -1;
            } else {
              drawnTracked = false;
            }
          } else {
            let pc = rows.length - 1;
            let hf = false;
            while (pc >= index && heights[pc] === 0) {
              if (marks[pc] === MARK_FOOTER) hf = true;
              pc -= 1;
            }
            if (pc >= index) {
              previousContent = pc;
              hasFooterAfter = hf;
              let bc = pc - 1;
              while (bc >= 0 && heights[bc] === 0) bc -= 1;
              beforeContent = bc;
            }
            drawnTracked = false;
          }
          messages.adoptShifted(previous!.layout, suffixDelta, rows.length);
          break;
        }
      }
    }
    const row = rows[index]!;
    if (
      carryFrom !== undefined &&
      index < carryLimit &&
      carried![index] !== 0 &&
      (index < carryWindow!.from || index >= carryWindow!.to) &&
      previousContent === carryContent &&
      beforeContent === carryBefore
    ) {
      const height = carryFrom.heights[index]!;
      marks[index] = carryFrom.marks![index]!;
      // At another width than its height's, the row keeps a remembered height (the `away` rows below).
      if (!resizing && carried![index] !== width) remembered = true;
      if (height > 0) {
        if (previousContent >= 0) gaps[index] = transcriptGap(marks[previousContent]!, marks[index]!) * gapScale;
        top += gaps[index]!;
        carryBefore = beforeContent = previousContent;
        carryContent = previousContent = index;
        hasFooterAfter = false;
      } else if (marks[index] === MARK_FOOTER) {
        hasFooterAfter = true;
      }
      tops[index] = top;
      heights[index] = height;
      top += height;
      carriedRows += 1;
      afterCarried = true;
      drawnTracked = false;
      continue;
    }
    if (afterCarried) {
      afterCarried = false;
      prevDrawn = prevDrawnRow(rows, index);
    }
    // The mark is taken against the row the gap comes from (`previousContent`, the last row with height), not the last non-bookkeeping row. Otherwise a 0 px run (a thought, a call the live line names, a run split by a steer) between a steer and "Thinking" marked a live step while the gap came from the steer: turn gap 32 where 24 is due.
    marks[index] = gridMark(
      row,
      previousContent >= 0 ? rows[previousContent] : prevDrawn,
      beforeContent >= 0 ? rows[beforeContent] : undefined,
    );
    messages.visit(
      row,
      index,
      carryFrom ? (index < carryLimit ? carryRows![index] : undefined) : previous?.rows[index],
    );
    if (nextDrawn <= index) {
      nextDrawn = index + 1;
      while (nextDrawn < rows.length && drawsNothingForEdges(rows[nextDrawn]!)) nextDrawn += 1;
    }
    const prev = prevDrawn;
    if (!drawsNothingForEdges(row)) {
      prevDrawn = row;
      prevDrawnOfLastIndex = lastDrawnIndex;
      lastDrawnIndex = index;
      if (suffixJoinMin >= 0 && index >= suffixJoinMin) suffixDrawnSeen += 1;
    }
    const edge = rowEdge(row, rows[nextDrawn], prev);
    const kept = known?.get(row);
    // The row's open state (rowOpenState.ts), read only when a remembered estimate could place it: an estimate from another open state is redone, from the stores the DOM opens from.
    const open = kept ? rowOpenState(sessionId, row) : undefined;
    const keptOpen = kept !== undefined && (kept.open ?? "") === open;
    const keptHere = heightAt(kept, width, edge, scale);
    let height: number;
    // The row's remembered height once this pass is through with it.
    let entry = keptOpen && kept.edge === edge && (kept.scale ?? 1) === scale ? kept : undefined;
    if (keptOpen && keptHere !== undefined) height = keptHere;
    else if (
      resizing &&
      (resizing.layout.scale ?? 1) === scale &&
      (index < resizing.from || index >= resizing.to) &&
      index < resizing.layout.heights.length &&
      resizing.rows[index] === row
    )
      // Out of view during a live resize: last width's height, never recorded as this width's.
      height = resizing.layout.heights[index]!;
    else {
      const away =
        near !== undefined &&
        kept !== undefined &&
        keptOpen &&
        kept.edge === edge &&
        (kept.scale ?? 1) === scale &&
        (index < near.from || index >= near.to);
      const customHeight = away && near.all ? undefined : measureOverride?.(row, width);
      const custom = customHeight !== undefined && Number.isFinite(customHeight) && customHeight >= 0;
      if (
        !custom &&
        index < roughBefore &&
        !kept &&
        (row.kind === "assistant" || row.kind === "user") &&
        row.text &&
        !row.received &&
        !cache.has(row.id)
      ) {
        // Above a cold open's measured rows: rough height, never recorded as this width's.
        height = fallbackRowHeight(
          row,
          width,
          edge?.startsWith("footer") === true,
          edge?.startsWith("last-turn") === true,
          edge?.endsWith(ACTIONS_EDGE) === true,
          sessionId,
        );
        if (height > 0) height += statusDelta(row, statusEdge(row, rows[nextDrawn], prev));
        rough = true;
        remembered = true;
        entry = undefined;
      } else if (away && (near.all || (!custom && row.text && !cache.has(row.id)))) {
        // Away from the view, at a new width or with prepared text gone (PREPARED_ROWS): its last height, not recorded as this width's. The drawn height replaces it on mount; a layout that measures it records this width's.
        height = kept.height;
        remembered = true;
      } else {
        // A reply measures in the reply's face (`proseFont`).
        measuringPart = row.kind === "assistant" ? "reply" : row.kind === "user" ? "prompt" : null;
        try {
          height = custom
            ? customHeight
            : edge === LIVE_STEP_EDGE
              ? liveStepHeight() * chromeScale
              : measuredRowHeight(
                  row,
                  width,
                  cache,
                  edge?.startsWith("footer") === true,
                  edge?.startsWith("last-turn") === true,
                  sessionId,
                  edge?.startsWith("continuation") === true,
                  edge?.endsWith(ACTIONS_EDGE) === true,
                );
        } finally {
          measuringPart = null;
        }
        // A row drawing nothing stays 0; a custom renderer's height is its own.
        if (!custom && height > 0) height += statusDelta(row, statusEdge(row, rows[nextDrawn], prev));
        entry = known ? withHeight(kept, width, height, edge, scale, open ?? rowOpenState(sessionId, row)) : undefined;
        if (entry) known!.set(row, entry);
      }
    }
    if (carried)
      carried[index] =
        entry !== undefined && entry.height === height && !entry.older?.length && entry.width > 0 ? entry.width : 0;
    if (carryFrom !== undefined && index < carryFrom.heights.length && carryFrom.heights[index]! > 0) {
      carryBefore = carryContent;
      carryContent = index;
    }
    if (height > 0) {
      if (previousContent >= 0) gaps[index] = transcriptGap(marks[previousContent]!, marks[index]!) * gapScale;
      top += gaps[index]!;
      beforeContent = previousContent;
      previousContent = index;
      hasFooterAfter = false;
      if (suffixJoinMin >= 0 && index >= suffixJoinMin) suffixContentSeen += 1;
    } else if (marks[index] === MARK_FOOTER) {
      hasFooterAfter = true;
    }
    tops[index] = top;
    heights[index] = height;
    top += height;
  }
  layoutWork.carried += carriedRows;
  layoutWork.walked += rows.length - start - carriedRows;
  const layout = {
    tops,
    heights,
    gaps,
    marks,
    tailGap: tailGap(marks[previousContent] ?? 0, marks[beforeContent] ?? 0, hasFooterAfter) * scale,
    restBand: restBand(hasFooterAfter) * scale,
    scale,
    ...(gapFactor !== 1 ? { gapScale: gapFactor } : {}),
    totalHeight: top,
    ...(remembered ? { remembered: true as const } : {}),
    ...(rough ? { rough: true as const } : {}),
    ...(chatKeepThoughts ? { keepThoughts: true as const } : {}),
  };
  layoutOpenRevs.set(layout, disclosureRevision());
  layoutTailMeta.set(layout, {
    rowCount: rows.length,
    lastDrawnIndex,
    prevDrawnOfLastIndex,
    lastContentIndex: previousContent,
    beforeLastContentIndex: beforeContent,
    hasFooterAfter,
    drawnTracked,
  });
  trimPreparedRows(cache);
  messages.finish(rows, layout);
  buffers?.wrote(layout);
  carry?.finish(rows, layout);
  return layout;
}

/// Places rows again over `estimate`, taking heights from `heightAt` when it has one. Nothing is measured: one pass over heights. `kept` leading rows keep their places from `previous`.
export function placeRows(
  estimate: ConversationLayout,
  heightAt: (index: number) => number | undefined,
  previous?: { layout: ConversationLayout; kept: number },
  /// Where the first row starts (ConversationLayout.origin); kept rows keep places only at it.
  origin = 0,
): ConversationLayout {
  const tops = new Float64Array(estimate.heights.length);
  const heights = new Float64Array(estimate.heights.length);
  // Gaps take the current Interface Size, not the estimate's (may predate a change); kept rows keep places only at the scale they were placed at.
  const scale = gridScale();
  const gapFactor = transcriptGapScale();
  const gapScale = scale * gapFactor;
  const kept =
    previous &&
    (previous.layout.scale ?? 1) === scale &&
    (previous.layout.gapScale ?? 1) === gapFactor &&
    (previous.layout.origin ?? 0) === origin
      ? Math.min(previous.kept, previous.layout.heights.length, heights.length)
      : 0;
  if (kept > 0) {
    tops.set(previous!.layout.tops.subarray(0, kept));
    heights.set(previous!.layout.heights.subarray(0, kept));
  }
  let top = kept > 0 ? tops[kept - 1]! + heights[kept - 1]! : origin;
  let previousContent = kept - 1;
  while (previousContent >= 0 && heights[previousContent] === 0) previousContent -= 1;
  let beforeContent = previousContent - 1;
  while (beforeContent >= 0 && heights[beforeContent] === 0) beforeContent -= 1;
  const marks = estimate.marks;
  for (let index = kept; index < heights.length; index += 1) {
    // A drawn 0 is a row drawing nothing (App.tsx drawnHeightOf): no room.
    const known = heightAt(index);
    const height = known !== undefined && known >= 0 ? known : estimate.heights[index];
    if (height > 0) {
      if (previousContent >= 0)
        top += marks ? transcriptGap(marks[previousContent]!, marks[index]!) * gapScale : (estimate.gaps?.[index] ?? 0);
      beforeContent = previousContent;
      previousContent = index;
    }
    tops[index] = top;
    heights[index] = height;
    top += height;
  }
  return {
    tops,
    heights,
    gaps: estimate.gaps,
    marks,
    tailGap: marks
      ? tailGap(marks[previousContent] ?? 0, marks[beforeContent] ?? 0, footerAfter(marks, heights)) * scale
      : estimate.tailGap,
    restBand: marks ? restBand(footerAfter(marks, heights)) * scale : estimate.restBand,
    scale,
    ...(gapFactor !== 1 ? { gapScale: gapFactor } : {}),
    totalHeight: top,
    ...(origin ? { origin } : {}),
  };
}

/// `layout` with its first row at `origin` (ConversationLayout.origin): one pass over tops, run only when room above changes, never per token.
export function withOrigin(layout: ConversationLayout, origin: number): ConversationLayout {
  const by = origin - (layout.origin ?? 0);
  if (by === 0) return layout;
  const tops = new Float64Array(layout.tops.length);
  for (let index = 0; index < tops.length; index += 1) tops[index] = layout.tops[index]! + by;
  const { origin: _, ...rest } = layout;
  return {
    ...rest,
    tops,
    totalHeight: layout.totalHeight + by,
    ...(origin ? { origin } : {}),
  };
}

/// A transcript placed by drawn heights: row geometry (gap-aware index once rows draw, the estimate's arrays before) plus the estimate's marks and tail metrics. No `tops`/`heights` arrays: readers ask `geometry`, so a drawn height or token never copies every row.
export type PlacedLayout = {
  geometry: LayoutGeometry;
  /// Content height: rows' end (origin included), or more where App adds room under them.
  totalHeight: number;
  gaps?: Float64Array;
  marks?: Uint8Array;
  tailGap?: number;
  scale?: number;
  gapScale?: number;
  restBand?: number;
  origin?: number;
};

/// Any placed transcript: estimate (arrays) or placement (geometry).
export type TranscriptLayout = ConversationLayout | PlacedLayout;

/// Geometry of either layout kind; O(1), no copy.
export const layoutGeometry = (layout: TranscriptLayout): LayoutGeometry => geometryOf(layout);

/// An unplaced estimate as a PlacedLayout at `origin` (before any row draws). O(1).
export function placedFromEstimate(estimate: ConversationLayout, origin = 0): PlacedLayout {
  const by = origin - (estimate.origin ?? 0);
  const { tops, heights, ...rest } = estimate;
  return {
    ...rest,
    geometry: geometryFromArrays(tops, heights, estimate.totalHeight, by),
    totalHeight: estimate.totalHeight + by,
    origin: origin || undefined,
  };
}

/// `layout` with its first row at `origin` (withOrigin for a placement). O(1).
export function placedWithOrigin(layout: PlacedLayout, origin: number): PlacedLayout {
  const by = origin - (layout.origin ?? 0);
  if (by === 0) return layout;
  const geometry = layout.geometry;
  const indexed = "index" in geometry ? (geometry as IndexedLayoutGeometry) : undefined;
  const moved: LayoutGeometry = indexed
    ? geometryFromIndex(indexed.index, indexed.origin + by)
    : {
        ...geometry,
        totalHeight: geometry.totalHeight + by,
        topAt: (at) => geometry.topAt(at) + by,
        upperBoundTop: (target) => geometry.upperBoundTop(target - by),
        scan: (from, to, visit) => geometry.scan(from, to, (at, top, height) => visit(at, top + by, height)),
      };
  return {
    ...layout,
    geometry: moved,
    totalHeight: layout.totalHeight + by,
    origin: origin || undefined,
  };
}

/// How far a collapsing row looks for drawn rows on either side (bookkeeping rows between are a handful at most).
const COLLAPSE_REACH = 64;

/// A row collapsing to nothing (a read "New since you looked" line shrinking; Leo, 2026-11-17: "in the periods here") is placed so rows under it move with it and nothing steps at 0. Drawn, it sits between drawn rows k above and n below with gaps A and B; gone, k and n are C apart. At `f` (drawn over estimated height, 0 to 1) it is a pass row (placedHeightIndex.ts PASS_MARK: no gap of its own) of height `h + f * (A + B - C)`, so k to n is `f * (A + h0 + B) + (1 - f) * C`: drawn at 1, gone at 0. Any row that marks itself collapsing.
export function collapsingHeight(
  index: number,
  height: number,
  estimate: ConversationLayout,
  marks: Uint8Array,
  drawnAt: (index: number) => number,
  between: (before: number, next: number) => number,
): { height: number; mark: number } {
  const full = estimate.heights[index]!;
  const f = full > 0 ? Math.min(1, Math.max(0, height / full)) : 1;
  let above = -1;
  for (let at = index - 1; at >= 0 && at >= index - COLLAPSE_REACH; at -= 1)
    if (drawnAt(at) > 0) {
      above = at;
      break;
    }
  let below = -1;
  for (let at = index + 1; at < marks.length && at <= index + COLLAPSE_REACH; at += 1)
    if (drawnAt(at) > 0) {
      below = at;
      break;
    }
  const mark = marks[index]!;
  const a = above >= 0 ? between(marks[above]!, mark) : 0;
  const b = below >= 0 ? between(mark, marks[below]!) : 0;
  const c = above >= 0 && below >= 0 ? between(marks[above]!, marks[below]!) : 0;
  return { height: Math.max(0, height + f * (a + b - c)), mark: PASS_MARK };
}

/// What a placement may skip: rows from `kept` up to `from` are the last placement's except `changed` (indices whose height may differ). Rows from `from` on are placed again.
export type PlacedReuse = {
  layout: PlacedLayout;
  kept: number;
  from?: number;
  changed?: readonly number[];
};

/**
 * `placeRows` through the gap-aware index (placedHeightIndex.ts): same results for every input, up to float rounding. A reused placement keeps its index; only `changed` rows and rows from `from` on are read, each O(log rows), so a token or drawn height costs O(log rows + rows placed again).
 * With no reusable `previous` (other scale or origin, no index) every row is read once.
 */
export function placeRowsIndexed(
  estimate: ConversationLayout,
  heightAt: (index: number) => number | undefined,
  previous?: PlacedReuse,
  /// Where the first row starts (ConversationLayout.origin); kept rows keep places only at it.
  origin = 0,
  /// Whether a row with a drawn height is collapsing (VirtualTranscript.tsx: holds `[data-row-collapsing]`): its gaps shrink with it (`collapsingHeight`).
  collapsingAt?: (index: number) => boolean,
): PlacedLayout {
  const count = estimate.heights.length;
  const scale = gridScale();
  const marks = estimate.marks;
  const gapFactor = transcriptGapScale();
  const gapScale = scale * gapFactor;
  const between = (before: number, next: number) => transcriptGap(before, next) * gapScale;
  const drawnAt = (index: number) => {
    // A drawn 0 is a row drawing nothing (App.tsx drawnHeightOf): no room.
    const known = heightAt(index);
    return known !== undefined && known >= 0 ? known : estimate.heights[index]!;
  };
  /// Collapsing rows by index, with their placed height and mark.
  const collapsing = new Map<number, { height: number; mark: number }>();
  const resolve = (index: number) => {
    const height = drawnAt(index);
    if (!marks || !collapsingAt || !(height > 0) || !collapsingAt(index)) return height;
    const placed = collapsingHeight(index, height, estimate, marks, drawnAt, between);
    collapsing.set(index, placed);
    return placed.height;
  };
  const markAt = (index: number) => collapsing.get(index)?.mark ?? marks?.[index];
  /// `marks` from `from` to `to`, with collapsing rows' marks included.
  const marksIn = (from: number, to: number) => {
    if (!marks) return undefined;
    let out: Uint8Array | undefined;
    for (const [at, placed] of collapsing)
      if (at >= from && at < to) (out ??= marks.slice(from, to))[at - from] = placed.mark;
    return out ?? marks.subarray(from, to);
  };
  const prior = previous?.layout.geometry;
  const reusable =
    previous &&
    prior &&
    "index" in prior &&
    (previous.layout.scale ?? 1) === scale &&
    (previous.layout.gapScale ?? 1) === gapFactor &&
    (previous.layout.origin ?? 0) === origin &&
    Boolean(previous.layout.marks) === Boolean(marks)
      ? (prior as IndexedLayoutGeometry).index
      : undefined;
  const kept = reusable ? Math.max(0, Math.min(previous!.kept, reusable.count, count)) : 0;
  let index: PlacedHeightIndex;
  if (!reusable || kept === 0) {
    const heights = new Float64Array(count);
    for (let at = 0; at < count; at += 1) heights[at] = resolve(at);
    index = PlacedHeightIndex.fromRows(heights, marksIn(0, count), marks ? undefined : estimate.gaps, {
      between: marks ? between : undefined,
    });
  } else {
    index = reusable;
    const from = Math.max(kept, Math.min(previous!.from ?? kept, reusable.count, count));
    for (const at of previous!.changed ?? [])
      if (at >= kept && at < from) {
        const height = resolve(at);
        index = index.update(at, height, markAt(at), marks ? undefined : estimate.gaps?.[at]);
      }
    const tail = new Float64Array(count - from);
    for (let at = from; at < count; at += 1) tail[at - from] = resolve(at);
    index = index.splice(from, tail, marksIn(from, count), marks ? undefined : estimate.gaps?.subarray(from, count));
  }
  const geometry = geometryFromIndex(index, origin);
  // A turn footer drawing nothing after the last drawn row (transcriptGrid.ts footerAfter): read only trailing non-drawing rows.
  let footer = false;
  if (marks)
    for (let at = count - 1; at >= 0 && index.heightAt(at) === 0; at -= 1)
      if (index.markAt(at) === MARK_FOOTER) {
        footer = true;
        break;
      }
  const { last, beforeLast } = index.lastMarks;
  return {
    geometry,
    totalHeight: geometry.totalHeight,
    gaps: estimate.gaps,
    marks,
    tailGap: marks ? tailGap(last, beforeLast, footer) * scale : estimate.tailGap,
    restBand: marks ? restBand(footer) * scale : estimate.restBand,
    scale,
    ...(gapFactor !== 1 ? { gapScale: gapFactor } : {}),
    ...(origin ? { origin } : {}),
  };
}

export function visibleLayoutRange(
  layoutModel: TranscriptLayout,
  scrollTop: number,
  viewportHeight: number,
  overscan = 4,
) {
  const geometry = layoutGeometry(layoutModel);
  if (geometry.count === 0) return { first: 0, last: 0 };
  const first = Math.max(0, geometry.upperBoundTop(Math.max(0, scrollTop)) - 1 - overscan);
  const last = Math.min(geometry.count, geometry.upperBoundTop(scrollTop + viewportHeight) + overscan);
  return { first, last };
}

export type RowRange = { first: number; last: number };

/// Sorted, non-overlapping ranges covering all of `ranges`.
export function mergeRowRanges(ranges: RowRange[]): RowRange[] {
  const merged: RowRange[] = [];
  for (const range of [...ranges].filter((each) => each.last > each.first).sort((a, b) => a.first - b.first)) {
    const previous = merged.at(-1);
    if (previous && range.first <= previous.last) previous.last = Math.max(previous.last, range.last);
    else merged.push({ ...range });
  }
  return merged;
}

/// Share of a scroll's last jump by which the next may differ and still be covered by the views `scrollLeadRanges` builds ahead (frame jitter of a paced fling).
export const PREDICTED_JITTER = 0.05;

/// Rows a transcript at `scrollTop` mounts while moving `delta` per scroll: the view plus `steps` scrolls ahead, capped at `maxLead`. Past the cap it also mounts each view the next `steps` frames reach, with a margin for uneven frames; rows between are never shown, so not built (cx-j33s4). A jump (over a view a frame: fling, scrollbar drag) mounts its view alone.
/// A moving scroll within the cap also keeps `trail` px behind the view mounted: dropping just-passed rows made a quick reversal show bare background for a frame (Leo, 2026-11-08: "hard cutoffs where there's no text at all"). A fling past the cap skips it: rows behind a jump were never mounted, and building them costs a frame.
export function scrollLeadRanges(
  layoutModel: TranscriptLayout,
  scrollTop: number,
  delta: number,
  viewportHeight: number,
  steps: number,
  maxLead: number,
  trail = 0,
): RowRange[] {
  const lead = Math.min(Math.abs(delta) * steps, maxLead);
  // A scroll moving over a view a frame never shows the rows between views: a jump, however far the cap reaches. Flings of 1,500 to 3,000 px a frame built up to 4 views of lead, about 3x the rows any frame drew, and the next layout read paid their restyle (Leo, 2026-11-16: "as in i scroll up and it loads the stuff").
  const jumping = Math.abs(delta) > Math.min(maxLead, viewportHeight);
  if (!jumping && Math.abs(delta) * steps <= maxLead) {
    const behind = delta === 0 ? 0 : trail;
    const top = delta < 0 ? scrollTop - lead : scrollTop - behind;
    return [visibleLayoutRange(layoutModel, top, viewportHeight + lead + behind)];
  }
  // A jump lands past the rows between views, so each frame mounts only its view: a fling of tens of viewports a frame (god session) built 5 viewports a frame that none showed. A view it lands short of (drag stops) is mounted by the commit that draws it.
  const contiguous = jumping ? 0 : lead;
  // A jump's frame view is left by the next frame: one row of overscan, not a margin.
  const overscan = jumping ? 1 : undefined;
  const ranges = [
    visibleLayoutRange(
      layoutModel,
      delta < 0 ? scrollTop - contiguous : scrollTop,
      viewportHeight + contiguous,
      overscan,
    ),
  ];
  // A jump builds no view ahead. The next view plus a viewport of margin either side was three views built and measured in a commit showing one; the fling builds its own view in its own commit anyway. In one harness at 3,000 rows, dropping it cut fling React p95 from 57 to 24 ms (Chromium) and 30 to 22 ms (WebKit, 7 pairs), no blank frame either way (2026-11-24).
  if (jumping) return ranges;
  const margin = Math.min(Math.abs(delta) / 4, viewportHeight / 2);
  // Build next views only while the margin holds a frame's unevenness (a few percent of its jump): past that, the next frame lands outside the window as often as in it, and builds its view in its own commit anyway.
  if (margin < Math.abs(delta) * PREDICTED_JITTER) return ranges;
  for (let step = 1; step <= steps; step += 1)
    ranges.push(
      visibleLayoutRange(layoutModel, scrollTop + delta * step - margin, viewportHeight + 2 * margin, overscan),
    );
  return mergeRowRanges(ranges);
}
import { lexer, Tokenizer, type Token, type Tokens } from "marked";
import { runStretches, staysInSight, stretchStart, toolGroups, type ToolGroup } from "./conversation/toolGroups";
import {
  callDisclosureKey,
  callDisclosureKeys,
  disclosureOpen,
  sendDisclosureKey,
  sessionKeepThoughts,
  viewChat,
} from "./conversation/transcriptDisclosureModel";
import { transcriptViewOf, type TranscriptView } from "./conversation/transcriptView";
import { groupDisclosureKey, runDisclosureKey, runLinks, thoughtIds } from "./conversation/turnRowsModel";
import { thoughtChoices } from "./conversation/thoughtChoices";
import { PREVIEW_LINES } from "./conversation/blockPartsModel";
import { blockWrapOf, fileBlockKind } from "./conversation/blockWrap";
import { toolFiles, type TurnFile } from "./diff";
import { cardOpen } from "./turnChanges/openStore";
import { runScroll } from "./conversation/runScroll.experiment";
import { acpmuxSendCalls } from "./conversation/acpmuxSends";
import { isFoldedRun } from "./conversation/toolRunSummary";
import { isQuietThought, isThought, mergeThoughts, thoughtParts } from "./conversation/thoughts";
import { RENDER_FRAME_MIN_HEIGHT } from "./conversation/renderCall";
import {
  DATE,
  isEmptyFooter,
  isFoldedCopy,
  NEXT_STEP,
  RENDER,
  THINKING,
  WALKTHROUGH,
  WORKED,
  WORKING,
} from "./conversation/turns";
import type { Walkthrough } from "./conversation/walkthroughModel";
import type { AcpmuxSessionEntry } from "./sessionList";
import { agentName, chatAgentName } from "./agents";
import { type Translate, translate, currentLanguage } from "./i18n";
import { recapHeight } from "./conversation/recapPoints";
import { lastBlockBoundary } from "./conversation/incrementalMarkdown";
import { chiefEnvelope } from "./conversation/chiefEnvelope";
import { chatColumn, type ChatColumn } from "./chatWidth";
import {
  chatCodeBlock,
  chatDensityTextScale,
  chatDisplay,
  chatDisplayVariables,
  currentChatMetrics,
  type ChatMetrics,
  drawnFontSize,
  transcriptGapScale,
} from "./chatDisplay";
import { EDIT_DIFF_LANE, editDiffBox } from "./conversation/editDiffBox";
import { experimentSwitchOn } from "../../experiments/switches";
import { userBubbleBox } from "./conversation/transcriptLook";
import { messageOpened } from "./conversation/incomingOpened";
import { rowOpenState } from "./conversation/rowOpenState";
import { inboxThreadKey } from "./conversation/inboxNotice";
import { foldsThreads, inboxNoticeLook } from "./conversation/inboxNoticeLook";
import { noticeRowLook } from "./conversation/noticeRowLook";
import { fitsLine, newestWholeKey, readForIds, THREAD_PAGE, threadRead } from "./conversation/inboxThreadRead";
import { inboxThreadLook } from "./conversation/inboxThreadLook";
import { CLAMP_MORE_HEIGHT, CLAMPED_LINES } from "./conversation/lineCut";
import { laneNotice } from "./conversation/laneReport";
import { receivedLook } from "./conversation/receivedLook";
import { MESSAGE_PREVIEW_LINE_PT, messageLineLook } from "./conversation/messageLineLook";
import { ROW_METRIC } from "./rowMetric";
import { replyHeight } from "./replyHeight";
import { parseAnnotatedPrompt, withoutAnnotationsRow } from "./annotations/annotationModel";
import { isDiagram, isUnlabeledLang } from "./conversation/codeShape";
import type { SurgeHold } from "./conversation/surgeHold";

/// Pane's fallback accessible name and problem-only header status. A retrying handshake (`connecting:`) says nothing here: retries are quiet, and a lasting failure is the line above the composer (HostError.tsx HostUnavailableLine), never a header Reconnecting (Leo, 2026-10-29: "Stop showing nonsense on load"). `hostRecovering`: the pane is re-asking the host after its daemon went away, so a dropped socket is quiet too.
export function paneHeader(
  snapshot: AcpmuxSnapshot,
  t: Translate = translate,
  { hostRecovering = false }: { hostRecovering?: boolean } = {},
): { title: string; status: string; detail?: string } {
  const harness = snapshot.summary?.harness;
  const title = harness
    ? chatAgentName(
        { harness, model: snapshot.summary?.model },
        snapshot.catalog?.find((entry) => entry.id === harness)?.name,
      )
    : t("header.agentChat");
  // Initial connecting, retrying and normal turn events are quiet.
  const connection = snapshot.connection;
  const failed = /^(error|failed)(:|$)/i.test(connection) || connection === "fork failed";
  const status =
    connection === "disconnected" && !hostRecovering ? t("header.disconnected") : failed ? t("header.failed") : "";
  if (!status) return { title, status };
  const reason = connection.includes(":") ? connection.slice(connection.indexOf(":") + 1).trim() : undefined;
  let rowError: string | undefined;
  if (failed && !reason) {
    for (let index = snapshot.rows.length - 1; index >= 0; index--) {
      rowError = snapshot.rows[index]?.error;
      if (rowError) break;
    }
  }
  return { title, status, detail: reason || rowError || status };
}

/** Source of acpmux's start model or effort: `saved` (acpmux defaults or the person's pick), `profile` (harness profile), `catalog` (model catalog default). */
export type StartSource = "saved" | "profile" | "harness" | "catalog";
