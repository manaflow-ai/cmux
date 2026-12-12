// Wire types of the `cmux.home.*` page namespace (CmuxNextApp/Pages/HomeChannelsPageProvider.swift).
// The host projects HomeSource data (local conversation owner plus Cloud owners) into these shapes.
// The page keeps a window as view state, never a second store. Times are ms since 1970.

import type { EndpointBackend } from "../shared/byoEndpoint";

/** The owner's parts per message (cmux-conversation and home-core `MAX_PARTS`): a bound on one
 * message, not a send; more files go as several messages (`messageGroups`). cap-allow: route */
export const MESSAGE_PARTS = 16;

export const HomeOps = {
  inbox: "cmux.home.inbox",
  page: "cmux.home.page",
  history: "cmux.home.history",
  thread: "cmux.home.thread",
  send: "cmux.home.send",
  read: "cmux.home.read",
  react: "cmux.home.react",
  search: "cmux.home.search",
  edit: "cmux.home.edit",
  retract: "cmux.home.retract",
  createGroup: "cmux.home.createGroup",
  resolveLink: "cmux.home.resolveLink",
  updateThread: "cmux.home.updateThread",
  pin: "cmux.home.pin",
  markUnread: "cmux.home.markUnread",
  /** The person views a conversation or stopped (`{conversation, viewing}`): Cloud viewing presence
   * (`cloud-conversation-presence-v1`). Local, or a daemon without it, sends nothing: `{sent}`. */
  view: "cmux.home.view",
  /** Attachment support of this host ({local, cloud}); absent op: none. */
  attachmentSupport: "cmux.home.attachmentSupport",
  /** One step of a chunked attachment upload (begin, chunk, commit, cancel). */
  attachmentUpload: "cmux.home.attachmentUpload",
  /** Bytes of one attachment variant, base64 (images show as data URLs, any page CSP). */
  attachmentRead: "cmux.home.attachmentRead",
  /** Short-lived URL of one attachment variant (video seeking, downloads). */
  attachmentUrl: "cmux.home.attachmentUrl",
  /** A participant's picture ({participant}): {avatar: {sha256, mediaType, data} | null}. */
  avatar: "cmux.home.avatar",
  runs: "cmux.home.runs",
  run: "cmux.home.run",
  /** Live text of a conversation's running runs ({conversation}): a `run.live` snapshot
   * (HomeLiveSnapshot), or null when a Cloud owner sends it as a live event. */
  live: "cmux.home.live",
  events: "cmux.home.events",
  /** What this host and its owners let the page do beyond messages (HomeCapabilities). */
  capabilities: "cmux.home.capabilities",
  /** People met so far and the Chiefs the page may add to a local conversation. */
  directory: "cmux.home.directory",
  /** Opens my direct message with a participant, or makes a conversation; `{conversation}`. */
  startConversation: "cmux.home.startConversation",
  /** Adds participants to a local conversation (`participants.add`). */
  invite: "cmux.home.invite",
  /** The Chief records (`chief.profile.list`). */
  chiefs: "cmux.home.chiefs",
  /** A Chief's name and role (the rest needs the person's gesture in the app). */
  chiefUpdate: "cmux.home.chiefUpdate",
  chiefAvatarSet: "cmux.home.chiefAvatarSet",
  /** A Chief's picture, base64 (`{mediaType, data}`), or null. */
  chiefAvatar: "cmux.home.chiefAvatar",
  /** Read-only snapshot of a local Chief's subagents and registered background processes. */
  chiefWork: "cmux.home.chiefWork",
  /** Ranks Cmd-K palette rows (`PaletteRankRequest` in, `{sections}` out) via the daemon's
   * `palette.rank`. */
  paletteRank: "cmux.home.paletteRank",
  /** My Send Later messages in a conversation (`{conversation}`): `{scheduled: HomeScheduled[]}`. */
  scheduled: "cmux.home.scheduled",
  /** One change of my Send Later queue (`HomeScheduleChange`): `{scheduled?: HomeScheduled}`. */
  schedule: "cmux.home.schedule",
} as const;

/** My Send Later message: the owner sends it as me at `sendAt` (ms) (`conversation-scheduled-v1`);
 * `failed` if the owner refused it then (`failure`: reason). */
export interface HomeScheduled {
  id: string;
  conversation: string;
  text: string;
  sendAt: number;
  state: "waiting" | "failed";
  failure?: string;
  threadRoot?: string;
  /** The files it carries (they send with it). */
  attachments: number;
}

/** `cmux.home.schedule`'s params. */
export type HomeScheduleChange =
  | {
      kind: "create";
      conversation: string;
      text: string;
      sendAt: number;
      attachments?: readonly HomeAttachment[];
      threadRoot?: string;
      replyTo?: string;
    }
  | { kind: "update"; id: string; sendAt?: number; text?: string }
  | { kind: "cancel"; id: string }
  | { kind: "sendNow"; id: string };

/** `cmux.home.capabilities`: an entry is hidden when its capability is missing. */
export interface HomeCapabilities {
  /** New message and channel (`conversation-create`, local owner). */
  start: boolean;
  /** Add people or Chiefs to a local conversation (`participants.add`). */
  invite: boolean;
  /** Create Chiefs, edit profile and picture (`chief-profile-ws-v1`). */
  chiefs: boolean;
  /** Local owner serves a scoped Chief work inventory (`chief-work-v1`). */
  chiefWork?: boolean;
  /** Send Later in local conversations (`conversation-scheduled-v1`). */
  sendLater?: boolean;
}

/** Tools a Chief may be granted (the daemon's closed catalog). */
export const CHIEF_TOOLS = ["spawn", "tell", "workspaces", "browser", "cloud_vms", "chiefs", "memory_import"] as const;
/** A new Chief's tools when none are named (the daemon's default). */
export const DEFAULT_CHIEF_TOOLS = ["spawn", "tell", "workspaces", "chiefs"] as const;
/** Harnesses a Chief's subagents may use (none checked: all). */
export const CHIEF_HARNESSES = ["claude", "codex", "opencode", "pi"] as const;

/** Engines a Chief's brain runs on (record's `engine.harness`). The first is the default, used when
 * none or "default" is named. Not the subagent grant above. */
export const CHIEF_BACKENDS = [
  { id: "claude", label: "chief.backend.claude" },
  { id: "codex", label: "chief.backend.codex" },
  { id: "unii", label: "chief.backend.unii" },
] as const;
export type ChiefBackend = (typeof CHIEF_BACKENDS)[number]["id"];
/** Engine a Chief starts on when none is picked. */
export const DEFAULT_CHIEF_BACKEND: ChiefBackend = "claude";

/** The engine id a record names; absent and "default" read as the default. */
export function chiefBackend(harness?: string): string {
  const id = harness?.trim().toLowerCase();
  return !id || id === "default" ? DEFAULT_CHIEF_BACKEND : id;
}

/** A Chief engine's display name ("Claude", "Codex", "UniiChat"); unknown ids show as is. */
export function chiefBackendLabel(t: (key: string) => string, harness?: string): string {
  const id = chiefBackend(harness);
  const known = CHIEF_BACKENDS.find((backend) => backend.id === id);
  return known ? t(known.label) : (harness?.trim() ?? id);
}

/** Engine chip on a Chief's row: only when not the default engine. */
export function chiefBackendChip(t: (key: string) => string, chief: HomeChief | undefined): string | undefined {
  if (!chief || chiefBackend(chief.engine?.harness) === DEFAULT_CHIEF_BACKEND) return undefined;
  return chiefBackendLabel(t, chief.engine?.harness);
}

/** A Chief record (`chief.profile.*`). */
export interface HomeChief {
  id: string;
  name: string;
  role: string;
  personality: string;
  instructions: string;
  tools: string[];
  harnesses: string[];
  selfEdit: string[];
  isDefault: boolean;
  rev: number;
  /** When the owner made the record (two owners' records differ by it). */
  createdAt: string;
  /** The picture's hash (bytes read once per hash). */
  avatar?: string;
  /** The Chief's backend (record's `engine`): acpmux harness id, model, effort. Absent: the owner's
   * default (Claude). The Chief editor changes it (`chief.profile.update`, after the harness check). */
  engine?: { harness?: string; model?: string; effort?: string };
  /** Only the person may change this Chief (`locked`): every Chief write is refused. */
  locked?: boolean;
}

/** A Chief's backend as the editor picks it: "" means the owner's default. */
export interface HomeChiefEngine {
  harness: string;
  model: string;
  effort: string;
}

/** One committed state of a Chief's record (`chief.profile.history`), newest first. */
export interface HomeChiefRevision {
  rev: number;
  /** When it was committed (ISO 8601). */
  at: string;
  /** Who made it: a Chief's id, or empty for the person. */
  actor: string;
  /** The operation (`chief.profile.update`, `chief.profile.undo`, ...). */
  operation: string;
  record: HomeChief;
}

/** An acpmux harness a Chief may run on (`_acpmux/harnesses` with probed models). */
export interface HomeChiefBackend {
  id: string;
  name: string;
  models: { id: string; name: string; efforts: string[]; defaultEffort?: string }[];
  defaultModel?: string;
  /** Why acpmux won't run it now (failed launcher check). */
  unavailable?: string;
}

/** Bring your own backend: an ACP agent command, or an Anthropic/OpenAI-compatible endpoint.
 * The key goes to the Keychain via the host; the page drops it after submit. */
export type HomeChiefByoBackend =
  | { kind: "command"; name: string; command: string; args: string[] }
  /** `id` and `replace` (the form's own earlier add, written again): shared/byoEndpoint.ts. */
  | EndpointBackend;

/** `_acpmux/harness/doctor {id, prompt: true}`: each step; the first failure with its fix. */
export interface HomeChiefDoctor {
  ok: boolean;
  steps: { name: string; ok: boolean; detail?: string; fix?: string }[];
}

/** A Chief's profile text as the sheet edits it. */
export interface HomeChiefProfile {
  name: string;
  role: string;
  personality: string;
  instructions: string;
}

/** What a page changes without the person's gesture (`cmux.home.chiefUpdate`). */
export type HomeChiefNames = Pick<HomeChiefProfile, "name" | "role">;

/** A Chief's grant (tools, harnesses): changed only by a click in the cmux app. */
export interface HomeChiefGrant {
  tools: string[];
  harnesses: string[];
}

/** Grant fields the person changed; others aren't sent (the owner keeps defaults). */
export type HomeChiefGrantChange = Partial<HomeChiefGrant>;

export type ParticipantKind = "human" | "agent";

export interface HomeParticipant {
  id: string;
  kind: ParticipantKind;
  name: string;
  /** A Chief (the user's own agent that runs the others). */
  chief: boolean;
}

/** chief and direct: one other participant; group: three or more, or several Chiefs. */
export type ConversationKind = "chief" | "direct" | "group";

export interface HomeConversation {
  id: string;
  owner: "local" | "cloud";
  title: string;
  kind: ConversationKind;
  participants: HomeParticipant[];
  lastSeq: number;
  rev: number;
  updatedAt: number;
  /** Creation time (hosts that send it; else updatedAt). */
  createdAt?: number;
  /** Messages after my read cursor. */
  unread: number;
  /** Others' read cursors (newest seq read) by participant id: my messages' Read receipts. */
  readCursors?: Readonly<Record<string, { seq: number }>>;
  /** Mentions of me after my read cursor (owner's count; 0 if it keeps none). */
  mentions: number;
  muted: boolean;
  /** Pinned by me (per-person owner state). */
  pinned: boolean;
  /** My pin order, lower first (conversation-inbox-state-v1; pin time in ms). */
  pinPosition?: number;
  /** I marked it unread (cursor stays); opening clears it. */
  markedUnread?: boolean;
  lastText?: string;
  /** When the last message was posted (list order and time; a read moves `updatedAt`). */
  lastAt?: number;
  /** The last message's author (list preview names it in a room). */
  lastAuthor?: string;
  /** Status of the last message's work part, if any (a Chief's live state). */
  lastWork?: "running" | "waiting" | "done" | "failed";
  /** A Chief's state as the owner derives it (home-inbox-v1): typing, runs, last work. */
  chiefState?: "working" | "waiting" | "idle";
}

export interface HomeMention {
  /** UTF-16 offset into `text`. */
  start: number;
  length: number;
  participant: string;
}

export type HomePart =
  | { type: "text"; text: string; mentions: HomeMention[] }
  | {
      type: "work";
      title: string;
      status: "running" | "waiting" | "done" | "failed";
      preview?: string;
      /** The acpmux session it names (machine name: never shown as text). */
      session?: string;
    }
  | HomeAttachment
  | HomeCard
  | HomeQuestion
  | HomeLinkPreviewPart
  | HomeLocation
  | HomeWidgetPart
  | { type: "other"; text: string };

/**
 * A `card` part only a Chief posts (https://github.com/manaflow-ai/cmux/issues/25830): a live browser
 * or computer-use card (its screenshot is an attachment record of the conversation), a Secure Store
 * sign-in card, or next-step chips.
 */
export type HomeCard =
  | {
      type: "card";
      kind: "browser";
      surface: "browser" | "computer";
      step: string;
      live: boolean;
      url?: string;
      target?: string;
      image?: HomeAttachment;
    }
  | { type: "card"; kind: "sign_in"; site: string; url?: string }
  | { type: "card"; kind: "next_steps"; choices: string[] };

/** An agent's chat widget (`Part::Widget`, cmux-conversation `widget.rs`;
 * plans/cmux-next/chat-widgets-DESIGN.md section 3): a Mac with the app draws a card from its
 * `cmux.chat.widget/1` export; elsewhere, and until it loads, the fallback. */
export interface HomeWidgetPart {
  type: "widget";
  /** The app id, `publisher/name`. */
  app: string;
  /** The interface the app implements (`cmux.chat.widget/1`). */
  widget: string;
  /** The export's input (a JSON object, data only). */
  props: Record<string, unknown>;
  /** Plain text for clients without the card (copy, search, previews). */
  fallback: string;
  url?: string;
}

/** One option of a question item (`QuestionItem.options`). */
export interface HomeQuestionOption {
  id: string;
  label: string;
  detail?: string;
  /** Shown beside the option (a Chief approval's allow option carries the request JSON). */
  preview?: { text: string; format: "monospace" | "markdown" | "html" };
}

/** One question of an ask (`QuestionItem`). */
export interface HomeQuestionItem {
  id: string;
  header?: string;
  prompt: string;
  options: HomeQuestionOption[];
  multiSelect: boolean;
  allowsOther: boolean;
}

/** Where a question stands; only its owner moves it out of pending. */
export type HomeQuestionState =
  | { kind: "pending" }
  | { kind: "cancelled" }
  | { kind: "answered"; selections: Record<string, { optionIds: string[]; other?: string }> };

/** A `question` part (cmux-tui spec/commands.md `Question`): an agent's question with options. A
 * Chief's permission card is one (`approval:<digest>` item, allow and deny). */
export interface HomeQuestion {
  type: "question";
  harness: "claude" | "codex" | "acp" | "chief";
  session: string;
  permission?: string;
  agent?: string;
  items: HomeQuestionItem[];
  state: HomeQuestionState;
}

/** A `link_preview` part: a link with the preview its sender fetched (receivers never fetch). */
export interface HomeLinkPreviewPart {
  type: "link_preview";
  url: string;
  title?: string;
  site?: string;
  /** Its picture, a blob of the conversation read by hash. */
  image?: HomeDerivedImage;
}

/** A shared place. */
export interface HomeLocation {
  type: "location";
  latitude: number;
  longitude: number;
  label?: string;
}

/** Derived image of an attachment (video poster, image preview): JPEG or WebP. */
export interface HomeDerivedImage {
  hash: string;
  mimeType: string;
  byteCount: number;
}

/** An `attachment` part (home-messaging.md section 2): a file the owner stores by SHA-256. */
export interface HomeAttachment {
  type: "attachment";
  hash: string;
  name: string;
  mimeType: string;
  byteCount: number;
  width?: number;
  height?: number;
  durationMs?: number;
  poster?: HomeDerivedImage;
  preview?: HomeDerivedImage;
}

/** `cmux.home.attachmentSupport`: which owners take attachments via this host. */
export interface HomeAttachmentSupport {
  local: boolean;
  cloud: boolean;
}

export interface HomeReaction {
  author: string;
  partIndex: number;
  /** The emoji shown (a tapback shows its emoji). */
  value: string;
  /** Tapback name (love, like, ...) if the reaction is one; sent back to undo it. */
  tapback?: string;
}

export interface HomeMessage {
  id: string;
  conversation: string;
  seq: number;
  author: string;
  createdAt: number;
  editedAt?: number;
  retracted: boolean;
  parts: HomePart[];
  reactions: HomeReaction[];
  /** The message part this one answers (an inline reply). */
  replyTo?: { message: string; partIndex: number };
  /** First message of the thread this belongs to (owners with threads). */
  threadRoot?: string;
  /** Author's idempotency key: an agent's reply carries its turn's key, ending its draft. */
  clientMessageId?: string;
  /** A thread root's object (title, owner, resolution); conversation-thread-objects-v1. */
  thread?: HomeThreadObject;
}

export type HomeThreadStatus = "open" | "resolved";

/** Owner's thread object on a root. Resolved only while no live reply has seq above
 * `resolved.seq`: a new reply reopens it (threadStatus in model.ts). */
export interface HomeThreadObject {
  /** Absent: show the root's first line (threadTitle in model.ts). */
  title?: string;
  /** A participant id: a person or a Chief. */
  owner?: string;
  resolved?: { by: string; at: number; seq: number };
}

/** `cmux.home.updateThread`: any participant sets a thread's title, status or owner. Empty
 * title or owner clears it; at least one field. The owner sends `thread.update`. */
export interface HomeThreadUpdate {
  conversation: string;
  root: string;
  title?: string;
  status?: HomeThreadStatus;
  owner?: string;
  idempotencyKey?: string;
}

/** One item of an agent's running reply (`conversation-draft`, ephemeral). A `fresh` item sets its
 * segment's text; another appends when its seq follows the last; `done` ends the turn. `turn` is
 * the idempotency key of the posted reply. Only `talk` text shows. */
export interface HomeDraftItem {
  conversation: string;
  participant: string;
  turn: string;
  segment: number;
  seq: number;
  talk: boolean;
  text: string;
  fresh: boolean;
  done: boolean;
}

export interface HomeInbox {
  me: HomeParticipant;
  conversations: HomeConversation[];
  rev: number;
  /** Owner keeps my pins and marks (conversation-inbox-state-v1): Pin and Mark as Unread only then. */
  inboxState?: boolean;
  /** Why the Cloud inbox read failed (absent: it answered, or no Cloud). Cloud rows are the last
   * good list; the page says so and rereads. Never a sign-out. */
  cloudError?: string;
}

/** `cmux.home.pin`: pin or unpin a conversation (pinned last, by pin time). */
export interface HomePinRequest {
  conversation: string;
  pinned: boolean;
  /** Pin's place in my grid (ms since 1970 plus tile index); absent: now for a new pin. A drag in
   * the Messages list numbers the whole grid. */
  position?: number;
  idempotencyKey?: string;
}

/** `cmux.home.markUnread`: flag a conversation unread, or clear it. */
export interface HomeMarkUnreadRequest {
  conversation: string;
  unread: boolean;
  idempotencyKey?: string;
}

/** One change of my list state of a conversation (pin, mark). */
export interface HomeInboxChange {
  conversation: string;
  pinned: boolean;
  pinPosition?: number;
  markedUnread: boolean;
}

/** Owner's stats of a thread root over every reply (not only the loaded window); retracted
 * replies count. Hosts before conversation-thread-v1 send none. */
export interface HomeThreadStats {
  root: string;
  replyCount: number;
  /** Newest reply's seq (absent: no reply); a loaded reply after it isn't counted yet. */
  lastReplySeq?: number;
  lastReplyAt?: number;
  /** The first three distinct reply authors. */
  authors: string[];
  /** Owner's derived status (absent before conversation-thread-objects-v1: open). */
  status?: HomeThreadStatus;
  title?: string;
  owner?: string;
  /** Only while resolved. */
  resolvedBy?: string;
  resolvedAt?: number;
}

export interface HomePage {
  conversation: HomeConversation;
  messages: HomeMessage[];
  /** Stats of the thread roots in `messages`. */
  threads?: HomeThreadStats[];
}

/** `cmux.home.history`: one older page. */
export interface HomeHistory {
  messages: HomeMessage[];
  threads?: HomeThreadStats[];
}

/** `cmux.home.thread`: the root, replies after `afterSeq` (ascending) and stats. */
export interface HomeThreadPage {
  root: HomeMessage;
  replies: HomeMessage[];
  hasMore: boolean;
  thread: HomeThreadStats;
}

/** One coalesced batch of owner events; the host sends at most one pending batch. */
export interface HomeEventBatch {
  connection?: "connecting" | "online" | "offline";
  /** Whole inbox changed (first connect, a gap): refetch `cmux.home.inbox`. */
  inboxStale?: boolean;
  conversations?: HomeConversation[];
  removed?: string[];
  messages?: HomeMessage[];
  /** Conversations whose open window must be refetched (gap, resubscribe). */
  stale?: string[];
  typing?: { conversation: string; participant: string; on: boolean }[];
  presence?: { conversation: string; participants: { participant: string; viewing: boolean }[] }[];
  /** Presence frames may be lost (stream overflow): viewer sets are unknown until the owner's next
   * whole set. */
  presenceLost?: boolean;
  /** Running replies, in order (applied before this batch's messages). */
  drafts?: HomeDraftItem[];
  /** My own list state changes (pins, marks), in order. */
  inbox?: HomeInboxChange[];
  /** Runs that changed: each run after the change and the steps it wrote. */
  runs?: HomeRunChange[];
  /** Participants whose picture changed (`participant-avatar-changed`). */
  avatars?: string[];
  /** A Chief's live run frames (`chief-live-v1`), in order; no owner stores them. */
  live?: HomeLiveFrame[];
  /** Conversations whose Send Later list changed (`conversation-scheduled-changed`). */
  scheduled?: string[];
}

/** One live frame of a running run (the "Live frames" contract both brains send). */
export type HomeLiveFrame =
  | {
      type: "step.delta";
      conversation: string;
      run: string;
      /** The run's agent (owner stamps it; run ids repeat across Cloud Chiefs). */
      author?: string;
      step: string;
      kind: "talk" | "thought";
      /** Per (run, step), from 0, +1 per frame. */
      seq: number;
      text: string;
      /** The step's last frame: its row with the whole text follows on the run. */
      final?: true;
    }
  | {
      type: "run.activity";
      conversation: string;
      run: string;
      author?: string;
      line: string;
      since: number;
      at: number;
    }
  | HomeLiveSnapshot;

/** Text so far of a conversation's running runs (`run.live`): on join, reconnect, gap. */
export interface HomeLiveSnapshot {
  type: "run.live";
  conversation: string;
  runs: {
    run: string;
    author?: string;
    steps: { step: string; kind: "talk" | "thought"; seq: number; text: string; final?: true }[];
    activity?: { line: string; since: number; at: number };
  }[];
}

export interface HomeSearchHit {
  conversation: string;
  message: HomeMessage;
}

/** `cmux.home.resolveLink`: what a conversation or message link opens (daemon
 * `conversation-link-resolve`). `path` runs from thread root to message. */
export interface HomeResolvedLink {
  conversation: string;
  message?: HomeMessage;
  threadRoot?: string;
  path: string[];
}

export type HomeRunStatus = "running" | "done" | "failed" | "cancelled";
export type HomeRunStepKind = "talk" | "thought" | "tool" | "note";

/** A file a tool call changed or read: texts kept when small. */
export interface HomeRunFile {
  path: string;
  oldText?: string;
  newText?: string;
  added?: number;
  removed?: number;
  line?: number;
}

/** A picture or recording a step made: an attachment record of the conversation. */
export interface HomeRunAttachment {
  hash: string;
  name: string;
  mimeType: string;
  byteCount: number;
  width?: number;
  height?: number;
  durationMs?: number;
}

/** One step of an agent run (`conversation-runs-v1`): reply segment, thought summary, tool call
 * with input and output, or note. `seq` is its place; `rev` grows with each write. */
export interface HomeRunStep {
  id: string;
  seq: number;
  at: number;
  rev: number;
  kind: HomeRunStepKind;
  status?: "running" | "done" | "failed";
  text?: string;
  truncated?: boolean;
  tool?: {
    name: string;
    kind?: string;
    title?: string;
    input?: unknown;
    output?: string;
    outputTruncated?: boolean;
    exitCode?: number;
    startedAt?: number;
    endedAt?: number;
    files: HomeRunFile[];
  };
  attachments: HomeRunAttachment[];
  links: { label: string; url: string }[];
}

/** One agent turn's trajectory. `turn` is the `clientMessageId` of the reply it ends with, so the
 * run shows on that reply; a running run with no reply shows as live work. */
export interface HomeRun {
  id: string;
  conversation: string;
  author: string;
  status: HomeRunStatus;
  startedAt: number;
  endedAt?: number;
  updatedAt: number;
  rev: number;
  stepCount: number;
  turn?: string;
  answers: string[];
  threadRoot?: string;
  title?: string;
  usage?: { input?: number; output?: number; cacheRead?: number; cacheWrite?: number };
  costUsd?: number;
  model?: string;
  harness?: string;
  error?: string;
  session?: { kind: string; id: string; host?: string };
  workspace?: string;
}

export interface HomeRunChange {
  run: HomeRun;
  steps: HomeRunStep[];
}

/** `cmux.home.runs`: runs of these reply keys, or newest runs before `beforeStartedAt`. */
export interface HomeRunList {
  runs: HomeRun[];
  hasMore: boolean;
  /** This owner returned every retained run answering the requested message ids. */
  answersComplete?: boolean;
}

/** `cmux.home.run`: a run and its steps written after `afterRev`. */
export interface HomeRunPage {
  run: HomeRun;
  steps: HomeRunStep[];
  hasMore: boolean;
}
