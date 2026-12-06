import type { BrowserWorkspaces } from "./browser/workspaces";
import type { ApprovedPlan } from "./approvedPlan";
import type { PromptHeads } from "./promptHeads";
import type { SentFrom } from "./conversation/sentFromHarness";
import type { PeerLinkDetail } from "./linkState";
import type { ComposerStatus } from "./composerStatusModel";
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
import type { MemoryOffer } from "./conversation/memoryInbox";
import type { PresetApproval } from "./conversation/presetApproval";
import type { TurnCopyPart } from "./conversation/turnCopy";
import type { LiveWait } from "./conversation/liveWait";
import type { GitHubConnectNeed } from "./conversation/githubConnect";
import { appHref, linkHref, safeHref } from "./replyHref";
import type { ShellRun } from "./shell/shellRuns";
import type { Subagent } from "./subagents/subagent";
import { BACKGROUND_TURN } from "./conversation/backgroundTurns";
import { TASK_LINE, type StartedTask } from "./conversation/taskLineKind";
import type { SubagentRetryNotice } from "./subagents/retryState";
import { SUBAGENT_DONE, SUBAGENT_STARTED } from "./subagents/subagentRows";
import type { ComposerAttachment } from "./attachments";
import type { SurgeHold } from "./conversation/surgeHold";
import type { StartedSession } from "./started/startedSessions";
import type { PlanBuild } from "./planBuild/planBuild";
import type { PasteRange } from "./conversation/promptCollapse";
import { hidesEveryCall, visibleToolItems } from "./conversation/mcpPresentation";
import type { ChatTool } from "./summary/chatTools";
import type { TaskGoal } from "./goal";
import type { Walkthrough } from "./conversation/walkthroughModel";
import type { AcpmuxSessionEntry } from "./sessionList";
import { chatAgentName } from "./agents";
import { chatColumn, type ChatColumn } from "./chatWidth";
import { type Translate, translate } from "./i18n";
import { isQuietThought, isThought, mergeThoughts } from "./conversation/thoughts";
import { isEmptyFooter, isFoldedCopy, THINKING, WORKED, WORKING } from "./conversation/turns";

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
  /// A failed turn a later turn finished after (conversation/turns.ts `markRecovered`): the chat went on
  /// (Continue, fork, new message), so its error card no longer draws (cmux#48434).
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
  };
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
  /// A risky step on a Cloud machine (acpmux fork_risky.rs, `cloud.autoCloud`): "Fork first" forks the
  /// machine under `clientKey` before the step; the copy stays as the checkpoint.
  forkOffer?: { machine: string; reason: string; clientKey: string };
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
  /// Codex/opencode, remoteEditing.ts); `unknown` is an older acpmux. Unset in fixtures.
  origin?: "local" | "remote" | "peer" | "unknown";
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
      newTab?: { model?: string; modelSource?: StartSource };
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


export { appHref, linkHref, safeHref };

export const QUEUED_MESSAGE = "queuedMessage";
export const PENDING_MESSAGES = "pendingMessages";
export const LANE_NOTICE_BATCH = "laneNoticeBatch";
export const MESSAGE_RUN = "messageRun";

export type AcpmuxMessageRun = {
  sent: number;
  received: number;
  work: AcpmuxActivity[];
  failed: number;
  running: boolean;
  rows: string[];
  messages?: string[];
  order?: string[];
};

export type PlainEditLabel = {
  key: string;
  path?: string;
  canonical?: string;
  failed?: true;
};

export type StatusEdge = "before-status" | "before-status-plain" | "before-reply" | "before-reply-plain";

export const rowFrameKey = (row: AcpmuxRow) => row.frame ?? row.id;

export const isLiveLine = (row: AcpmuxRow) => row.below === true && (row.kind === WORKING || row.kind === THINKING);

const isIncomingLine = (kind: string | undefined) => kind === "message" || kind === "notice";
const isIncomingRunLine = (kind: string | undefined) => isIncomingLine(kind) || kind === "inbox";

export const isLineRow = (row: AcpmuxRow) =>
  row.kind === LANE_NOTICE_BATCH ||
  row.kind === MESSAGE_RUN ||
  row.kind === PENDING_MESSAGES ||
  (row.kind === "user" && !row.received && isIncomingRunLine(row.incoming?.kind));

const drawsNothing = (row: AcpmuxRow) =>
  row.incoming?.kind === "hidden" || row.kind === "sessionStart" || hidesEveryCall(row);

export function nextDrawnRow(rows: readonly AcpmuxRow[], index: number): AcpmuxRow | undefined {
  for (let next = index + 1; next < rows.length; next += 1) if (!drawsNothing(rows[next]!)) return rows[next];
  return undefined;
}

export function prevDrawnRow(rows: readonly AcpmuxRow[], index: number): AcpmuxRow | undefined {
  for (let prev = index - 1; prev >= 0; prev -= 1) if (!drawsNothing(rows[prev]!)) return rows[prev];
  return undefined;
}

export function wokenGapLook(): "block" | "turn" | "tail" {
  const set = typeof document === "undefined" ? undefined : document.documentElement.dataset.wokenGap;
  return set === "turn" || set === "tail" ? set : "block";
}

const wokenUnderFooter = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  row.kind === "activity" &&
  row.inBackground !== undefined &&
  prev !== undefined &&
  prev.inBackground !== row.inBackground &&
  prev.kind === "turnSummary" &&
  !isEmptyFooter(prev);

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

export function plainEditLabels(items: readonly AcpmuxActivity[]): PlainEditLabel[] {
  const out: PlainEditLabel[] = [];
  const at = new Map<string, number>();
  items.forEach((item, index) => {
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

export const hasReplyActions = (_row: AcpmuxRow, _next: AcpmuxRow | undefined) => false;

export const isBeforeFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "assistant" &&
  (next?.kind === "turnSummary" || ((next?.kind === WORKING || next?.kind === THINKING) && next.below === true));

export const keepsReplyRoom = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "assistant" &&
  next !== undefined &&
  !isBeforeFooter(row, next) &&
  row.streaming !== true &&
  (row.settled !== true || row.foldedReply === true) &&
  (row.text ?? "").trim().length > 0;

export function isEditCard(row: AcpmuxRow): boolean {
  if (row.kind !== "activity" || row.foldRun !== undefined || isFoldedCopy(row)) return false;
  for (const item of row.items ?? []) {
    if ((item.tool?.kind === "edit" || item.tool?.kind === "fileChange") && item.tool.status !== "pending") return true;
  }
  return false;
}

function isToolRun(row: AcpmuxRow): boolean {
  const card = row.foldRun === undefined && !isFoldedCopy(row);
  let tool = false;
  for (const item of visibleToolItems(row.items) ?? []) {
    if (!item.tool) continue;
    tool = true;
    if (card && (item.tool.kind === "edit" || item.tool.kind === "fileChange") && item.tool.status !== "pending") {
      return false;
    }
  }
  return tool;
}

const isStatusKind = (row: AcpmuxRow) =>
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

export const isStatusRow = (row: AcpmuxRow | undefined) =>
  row !== undefined && (row.kind === "user" ? isIncomingLine(row.incoming?.kind) : isStatusKind(row));

export const isLiveStep = (row: AcpmuxRow, prev: AcpmuxRow | undefined) =>
  isLiveLine(row) &&
  prev !== undefined &&
  (prev.kind === "activity" ||
    prev.kind === PENDING_MESSAGES ||
    prev.kind === LANE_NOTICE_BATCH ||
    isStatusRow(prev));

export const statusEdge = (
  row: AcpmuxRow,
  next: AcpmuxRow | undefined,
  prev: AcpmuxRow | undefined,
): StatusEdge | undefined =>
  row.kind === "assistant"
    ? isStatusRow(next) && !isBeforeFooter(row, next) && !keepsReplyRoom(row, next)
      ? hasReplyActions(row, next)
        ? "before-status"
        : "before-status-plain"
      : undefined
    : next?.kind === "assistant" && prev?.kind === "assistant" && isStatusRow(row)
      ? hasReplyActions(prev, row)
        ? "before-reply"
        : "before-reply-plain"
      : undefined;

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

const isBlankFooter = (row: AcpmuxRow) =>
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

export function finalFooterId(rows: readonly AcpmuxRow[]): string | undefined {
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "turnSummary" && !isBlankFooter(row)) return row.id;
    if (row.kind === "turnSummary") continue;
    if (row.lastTurn || isTurnWork(row)) return undefined;
    if (row.kind === "user" && !row.incoming && row.received === undefined) return undefined;
  }
  return undefined;
}

export const isContinuationFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "turnSummary" &&
  next !== undefined &&
  (next.kind === "assistant" ||
    next.kind === "activity" ||
    next.kind === WORKED ||
    next.kind === WORKING ||
    next.kind === THINKING);

export const onlyQuietThoughts = (row: AcpmuxRow) =>
  row.kind === "activity" &&
  !row.live &&
  (row.items?.length ?? 0) > 0 &&
  mergeThoughts(row.items!).every((item) => isThought(item) && isQuietThought(item));

export const isOverlayFooter = (row: AcpmuxRow) => row.kind === "turnSummary" && isEmptyFooter(row);

// settled-spacing: rest-gap
export const REST_GAP = 56;

const PAGE_EDGE = 20;
const interfaceScale = (): number => {
  if (typeof document === "undefined") return 1;
  const raw = Number.parseFloat(document.documentElement?.style?.getPropertyValue?.("--cmux-interface-scale") ?? "");
  return Number.isFinite(raw) && raw > 0 ? raw : 1;
};

export const transcriptColumnSpan = (paneWidth: number, { min, max }: ChatColumn = chatColumn()) =>
  Math.min(max, Math.max(min, paneWidth));

export function transcriptColumn(paneWidth: number, chat: ChatColumn = chatColumn(), endReserve = 0) {
  const column = transcriptColumnSpan(paneWidth, chat);
  const inset = Math.max(PAGE_EDGE * interfaceScale(), (paneWidth - column) / 2);
  const insetEnd = Math.max(inset, endReserve);
  return { inset, insetEnd, width: paneWidth - inset - insetEnd };
}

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
export type StartSource = "saved" | "profile" | "catalog";
