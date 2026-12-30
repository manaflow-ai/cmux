// The `cmux.home.*` page namespace, served from the cmux daemon over WebSocket (ws-conversations-v1): the
// local owner's raw `conversation-*` commands and `subscribe` events projected into the page's shapes
// (types.ts), with the same rules as the app's Home (CmuxHomeCore `ConversationSummary.kind`/`unreadCount`,
// HomeCoreMapping). No Swift in the data path, so it runs in a plain browser, web view, Chromium and GPUI.
// Cloud conversations come through the same daemon (cloudHome.ts, ws-cloud-conversations-v1) into one inbox.
// If the local conversations live on another daemon (Chief home's `owner` in `cmux.host.credential.load`),
// local commands/events go to that socket and Cloud stays on the build daemon.
// Slice 3 moves this projection into the daemon as `home.*` operations.
import { utf8Encoder } from "../../ui/utf8";
import { pageError, type PageClient, type PageCallOptions, type PageHandler } from "../shared/pageClient";
import { PAGE_CONNECTION } from "../shared/pageStreams";
import type { DaemonError, DaemonSocket } from "../shared/daemonSocket";
import { CloudHome, WS_CLOUD_CAPABILITY, cloudReason } from "./cloudHome";
import { DaemonPeople } from "./daemonPeople";
import {
  fixtureRank,
  PALETTE_RANK_V1,
  PALETTE_RANK_V2,
  rankPalette,
  type PaletteRankBatchReply,
  type PaletteRankEntry,
} from "./paletteRank";
import { AttachmentService, messageGroups } from "./attachmentService";
import { INLINE_TEXT_BYTES, TextUpload } from "./textUpload";
import {
  HomeOps,
  type HomeAttachment,
  type HomeChiefNames,
  type HomeConversation,
  type HomeDerivedImage,
  type HomeEventBatch,
  type HomeInboxChange,
  type HomeLiveFrame,
  type HomeLiveSnapshot,
  type HomeMessage,
  type HomeParticipant,
  type HomeLinkPreviewPart,
  type HomeLocation,
  type HomeWidgetPart,
  type HomePart,
  type HomeQuestion,
  type HomeQuestionItem,
  type HomeQuestionOption,
  type HomeQuestionState,
  type HomeReaction,
  type HomeResolvedLink,
  type HomeRun,
  type HomeRunStep,
  type HomeThreadObject,
  type HomeThreadStats,
  type HomeScheduled,
} from "./types";

type Json = Record<string, unknown>;

const LOCAL_USER = "user_local";
/** `thread.update`, `Message.thread` and the stats' thread object fields. */
const THREAD_OBJECTS_CAPABILITY = "conversation-thread-objects-v1";
/** My own pins and marks: `conversation-inbox-op`, list fields, `conversation-inbox-changed`,
 * `cloud-inbox-op` (Cloud `inbox.pin`, `inbox.mark_unread`). */
const INBOX_STATE_CAPABILITY = "conversation-inbox-state-v1";
/** `home-inbox`: the owner derives list rows (kind, name, unread, preview, Chief state, my pins and
 * marks) once for every view; the page shows them instead of projecting summaries. */
const HOME_INBOX_CAPABILITY = "home-inbox-v1";
/** Send Later on the local owner: `conversation-scheduled-list`, `-op`, `-changed` (my messages only). */
const SCHEDULED_CAPABILITY = "conversation-scheduled-v1";
/** Attachment uploads, reads and download links on this WebSocket (local conversations). */
const WS_ATTACHMENTS_CAPABILITY = "ws-attachments-v1";
/** The same attachment commands for cloud conversations, via the daemon's lease. */
const CLOUD_ATTACHMENTS_CAPABILITY = "cloud-attachments-v1";
/** Attachment steps the page may send (the owner checks every field). */
const UPLOAD_STEPS = new Set(["begin", "chunk", "commit", "cancel"]);
const CHIEF = {
  id: "agent_mux",
  kind: "agent",
  display_name: "Chief",
  agent_class: "mux",
  acp_session: "mux",
};
const TAPBACK_EMOJI: Record<string, string> = {
  love: "❤️",
  like: "👍",
  dislike: "👎",
  laugh: "😂",
  emphasize: "‼️",
  question: "❓",
};
const MAX_PAGE = 200;
/** Agent runs (`conversation-run*`; `conversation-run-changed` event when asked). */
const RUNS_CAPABILITY = "conversation-runs-v1";
const RUN_ANSWERS_CAPABILITY = "conversation-run-answers-v1";
/** A Cloud Chief's runs via the daemon (`cloud-conversation-run*`). */
const CLOUD_RUNS_CAPABILITY = "cloud-conversation-runs-v1";
/** A Chief's live run frames (`conversation-live*`; `conversation-live` event when asked). */
const LIVE_CAPABILITY = "chief-live-v1";
/** Cloud Chief live frames via the daemon (`cloud-conversation-live`). */
const CLOUD_LIVE_CAPABILITY = "cloud-chief-live-v1";
/** The daemon passes `cloud-conversation-typing` to connections that echo this. */
const CLOUD_TYPING_CAPABILITY = "cloud-conversation-typing-v1";
/** `cloud-conversation-presence {conversation, viewing}`; the event goes only to connections that echo this. */
export const CLOUD_PRESENCE_CAPABILITY = "cloud-conversation-presence-v1";
/** Participant pictures (`participant.avatar.get`, `cloud-participant-avatar-get`, `participant-avatar-changed` event when asked). */
const AVATARS_CAPABILITY = "participant-avatars-v1";
/** The local owner ranks palette rows (`palette.rank`, shared ranker). */
const PALETTE_RANK_CAPABILITY = "palette-rank-v1";
/** `palette.rank` with `typoPass`, `strictMatches` and caps fitting any title/name. */
const PALETTE_RANK_V2_CAPABILITY = "palette-rank-v2";

const time = (value: unknown): number => (typeof value === "string" ? Date.parse(value) || 0 : 0);
const num = (value: unknown): number => (typeof value === "number" ? value : 0);
const bounded = (value: unknown, fallback: number): number =>
  Math.min(Math.max(typeof value === "number" ? value : fallback, 1), MAX_PAGE);

function participant(raw: Json): HomeParticipant {
  const chief = raw.kind === "agent" && raw.agent_class === "mux";
  return {
    id: String(raw.id),
    kind: raw.kind === "agent" ? "agent" : "human",
    // Chiefs keep their own names; a nameless one is "Chief".
    name: String(raw.display_name || (chief ? "Chief" : raw.id)),
    chief,
  };
}

const WORK_PART_STATUSES = new Set(["running", "waiting", "done", "failed"]);

function part(raw: Json): HomePart {
  switch (raw.type) {
    case "text": {
      const runs = raw.runs as Json[] | undefined;
      const mentions: { start: number; length: number; participant: string }[] = [];
      if (runs) {
        for (let i = 0; i < runs.length; i += 1) {
          const run = runs[i]!;
          if (typeof run.mention === "string") {
            mentions.push({
              start: num(run.start),
              length: num(run.length),
              participant: run.mention,
            });
          }
        }
      }
      return {
        type: "text",
        text: String(raw.text ?? ""),
        mentions,
      };
    }
    case "work": {
      const status = WORK_PART_STATUSES.has(String(raw.status)) ? raw.status : "running";
      return {
        type: "work",
        title: String(raw.session ?? ""),
        session: String(raw.session ?? ""),
        status: status as "running",
        preview: raw.preview as string | undefined,
      };
    }
    case "attachment":
      return attachmentPart(raw);
    case "question":
      // The owner's question part (spec/commands.md `Question`; Swift `AgentQuestion(conversationPart:)`).
      return questionPart(raw) ?? { type: "other", text: "question" };
    case "link_preview": {
      const link: HomeLinkPreviewPart = { type: "link_preview", url: String(raw.url ?? "") };
      if (typeof raw.title === "string" && raw.title) link.title = raw.title;
      if (typeof raw.site === "string" && raw.site) link.site = raw.site;
      const image = derivedImage(raw.image);
      if (image) link.image = image;
      return link;
    }
    case "location": {
      if (typeof raw.latitude !== "number" || typeof raw.longitude !== "number")
        return { type: "other", text: "location" };
      const place: HomeLocation = { type: "location", latitude: raw.latitude, longitude: raw.longitude };
      if (typeof raw.label === "string" && raw.label) place.label = raw.label;
      return place;
    }
    case "widget":
      return widgetPart(raw);
    default:
      return { type: "other", text: unknownPartText(raw) };
  }
}

/** A stored `widget` part (Swift `HomeWireMapping`): text is its fallback, else its link. */
export function widgetPart(raw: Json): HomePart {
  const fallback = typeof raw.fallback === "string" ? raw.fallback : "";
  const url = typeof raw.url === "string" && raw.url ? raw.url : undefined;
  if (typeof raw.app !== "string" || !raw.app || !fallback) return { type: "other", text: fallback || url || "" };
  const props = raw.props && typeof raw.props === "object" && !Array.isArray(raw.props) ? (raw.props as Json) : {};
  const widget: HomeWidgetPart = {
    type: "widget",
    app: raw.app,
    widget: typeof raw.widget === "string" && raw.widget ? raw.widget : "cmux.chat.widget/1",
    props,
    fallback,
  };
  if (url) widget.url = url;
  return widget;
}

/** A part type this page doesn't draw, as native showed it (HomeCoreMapping): its link, else its type
 * (ConversationPart.plainText). Widgets go to `widgetPart`. */
export function unknownPartText(raw: Json): string {
  if (typeof raw.url === "string" && raw.url) return raw.url;
  return String(raw.type ?? "");
}

const HARNESSES = new Set(["claude", "codex", "acp", "chief"]);
const PREVIEW_FORMATS = new Set(["monospace", "markdown", "html"]);

/** A stored `question` part, or undefined if it isn't one (no session or readable item). */
export function questionPart(raw: Json): HomeQuestion | undefined {
  const session = optStr(raw.session);
  if (session === undefined || !Array.isArray(raw.items)) return undefined;
  const items: HomeQuestionItem[] = [];
  for (const entry of raw.items as unknown[]) {
    if (!entry || typeof entry !== "object") continue;
    const item = entry as Json;
    const id = optStr(item.id);
    const prompt = optStr(item.prompt);
    if (id === undefined || prompt === undefined) continue;
    const options: HomeQuestionOption[] = [];
    for (const value of Array.isArray(item.options) ? (item.options as unknown[]) : []) {
      if (!value || typeof value !== "object") continue;
      const option = value as Json;
      const optionId = optStr(option.id);
      const label = optStr(option.label);
      if (optionId === undefined || label === undefined) continue;
      const out: HomeQuestionOption = { id: optionId, label };
      if (optStr(option.detail) !== undefined) out.detail = String(option.detail);
      const preview = option.preview as Json | undefined;
      if (preview && typeof preview === "object" && typeof preview.text === "string") {
        const format = PREVIEW_FORMATS.has(String(preview.format)) ? preview.format : "monospace";
        out.preview = { text: preview.text, format: format as "monospace" };
      }
      options.push(out);
    }
    const shown: HomeQuestionItem = {
      id,
      prompt,
      options,
      multiSelect: item.multi_select === true,
      allowsOther: item.allows_other !== false,
    };
    if (optStr(item.header) !== undefined) shown.header = String(item.header);
    items.push(shown);
  }
  if (!items.length) return undefined;
  const question: HomeQuestion = {
    type: "question",
    harness: (HARNESSES.has(String(raw.harness)) ? raw.harness : "chief") as HomeQuestion["harness"],
    session,
    items,
    state: questionState(raw.state),
  };
  if (optStr(raw.permission) !== undefined) question.permission = String(raw.permission);
  if (optStr(raw.agent) !== undefined) question.agent = String(raw.agent);
  return question;
}

function questionState(raw: unknown): HomeQuestionState {
  const state = raw && typeof raw === "object" ? (raw as Json) : {};
  if (state.kind === "cancelled") return { kind: "cancelled" };
  if (state.kind !== "answered") return { kind: "pending" };
  const answer = state.answer && typeof state.answer === "object" ? (state.answer as Json) : {};
  const selections: Record<string, { optionIds: string[]; other?: string }> = {};
  const raws = answer.selections && typeof answer.selections === "object" ? (answer.selections as Json) : undefined;
  if (raws) {
    for (const item in raws) {
      if (!Object.hasOwn(raws, item)) continue;
      const value = raws[item];
      const selection = value && typeof value === "object" ? (value as Json) : undefined;
      const ids: string[] = [];
      if (selection && Array.isArray(selection.option_ids)) {
        for (let i = 0; i < selection.option_ids.length; i += 1) {
          const id = selection.option_ids[i];
          if (typeof id === "string") ids.push(id);
        }
      }
      selections[item] = { optionIds: ids };
      if (selection && typeof selection.other === "string") selections[item].other = selection.other;
    }
  }
  return { kind: "answered", selections };
}

function derivedImage(raw: unknown): HomeDerivedImage | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const image = raw as Json;
  return {
    hash: String(image.hash ?? ""),
    mimeType: String(image.mime_type ?? ""),
    byteCount: num(image.byte_count),
  };
}

function attachmentPart(raw: Json): HomeAttachment {
  const part: HomeAttachment = {
    type: "attachment",
    name: String(raw.name ?? ""),
    mimeType: String(raw.mime_type ?? ""),
    byteCount: num(raw.byte_count),
    hash: String(raw.hash ?? ""),
  };
  if (typeof raw.width === "number") part.width = raw.width;
  if (typeof raw.height === "number") part.height = raw.height;
  if (typeof raw.duration_ms === "number") part.durationMs = raw.duration_ms;
  const poster = derivedImage(raw.poster);
  if (poster) part.poster = poster;
  const preview = derivedImage(raw.preview);
  if (preview) part.preview = preview;
  return part;
}

/** The owner's wire form of an attachment part. */
function wireAttachment(value: unknown): Json {
  if (!value || typeof value !== "object") throw pageError("cmux.page.invalid_params", "attachments");
  const part = value as HomeAttachment;
  const image = (derived: HomeDerivedImage) => ({
    hash: String(derived.hash),
    mime_type: String(derived.mimeType),
    byte_count: num(derived.byteCount),
  });
  const wire: Json = {
    type: "attachment",
    hash: String(part.hash),
    name: String(part.name),
    mime_type: String(part.mimeType),
    byte_count: num(part.byteCount),
  };
  if (typeof part.width === "number") wire.width = part.width;
  if (typeof part.height === "number") wire.height = part.height;
  if (typeof part.durationMs === "number") wire.duration_ms = part.durationMs;
  if (part.poster) wire.poster = image(part.poster);
  if (part.preview) wire.preview = image(part.preview);
  return wire;
}

function reaction(raw: Json): HomeReaction {
  const kind = (raw.kind ?? {}) as { tapback?: string; emoji?: string };
  const base = { author: String(raw.author), partIndex: num(raw.part_index) };
  if (kind.tapback) return { ...base, value: TAPBACK_EMOJI[kind.tapback] ?? kind.tapback, tapback: kind.tapback };
  return { ...base, value: String(kind.emoji ?? "") };
}

export function message(raw: Json): HomeMessage {
  const retracted = typeof raw.retracted_at === "string";
  const replyTo = raw.reply_to as { message_id: string; part_index: number } | undefined;
  const result: HomeMessage = {
    id: String(raw.id),
    conversation: String(raw.conversation),
    seq: num(raw.seq),
    author: String(raw.author),
    createdAt: time(raw.created_at),
    retracted,
    parts: retracted ? [] : ((raw.parts as Json[] | undefined) ?? []).map(part),
    reactions: ((raw.reactions as Json[] | undefined) ?? []).map(reaction),
    clientMessageId: String(raw.client_msg_id ?? ""),
  };
  if (raw.edited_at) result.editedAt = time(raw.edited_at);
  const thread = raw.thread as Json | undefined;
  if (thread && typeof thread === "object") {
    const object: HomeThreadObject = {};
    if (typeof thread.title === "string") object.title = thread.title;
    if (typeof thread.owner === "string") object.owner = thread.owner;
    const resolved = thread.resolved as Json | undefined;
    if (resolved && typeof resolved === "object")
      object.resolved = { by: String(resolved.by), at: time(resolved.at), seq: num(resolved.seq) };
    result.thread = object;
  }
  if (replyTo) result.replyTo = { message: replyTo.message_id, partIndex: replyTo.part_index };
  // The owner's root only: a reply without one belongs to the thread of the message it answers, which the
  // window resolves (`withThreadRoots`, `threadOf`); that target may be a thread reply.
  if (typeof raw.thread_root === "string") result.threadRoot = raw.thread_root;
  return result;
}

const opt = <T>(value: T | undefined | null): T | undefined => (value === null ? undefined : value);
const optNum = (value: unknown): number | undefined => (typeof value === "number" ? value : undefined);
const optStr = (value: unknown): string | undefined => (typeof value === "string" ? value : undefined);

/** A run as the owner sends it (`conversation-runs-v1`, snake_case), in the page's shape. */
export function run(raw: Json): HomeRun {
  const status = ["running", "done", "failed", "cancelled"].includes(String(raw.status)) ? raw.status : "running";
  const usage = raw.usage as Json | undefined;
  const session = raw.session as Json | undefined;
  const result: HomeRun = {
    id: String(raw.id),
    conversation: String(raw.conversation),
    author: String(raw.author),
    status: status as HomeRun["status"],
    startedAt: num(raw.started_at),
    // 0 when the owner does not say (a Cloud brain's runs): never read as stalled.
    updatedAt: num(raw.updated_at),
    rev: num(raw.rev),
    stepCount: num(raw.step_count),
    answers: ((raw.answers as unknown[] | undefined) ?? []).map(String),
  };
  if (typeof raw.ended_at === "number") result.endedAt = raw.ended_at;
  for (const [from, to] of [
    ["turn", "turn"],
    ["thread_root", "threadRoot"],
    ["title", "title"],
    ["model", "model"],
    ["harness", "harness"],
    ["error", "error"],
    ["workspace", "workspace"],
  ] as const) {
    const value = optStr(raw[from]);
    if (value !== undefined) result[to] = value;
  }
  if (typeof raw.cost_usd === "number") result.costUsd = raw.cost_usd;
  if (usage && typeof usage === "object")
    result.usage = {
      input: optNum(usage.input),
      output: optNum(usage.output),
      cacheRead: optNum(usage.cache_read),
      cacheWrite: optNum(usage.cache_write),
    };
  if (session && typeof session === "object")
    result.session = {
      kind: String(session.kind),
      id: String(session.id),
      host: opt(optStr(session.host)),
    };
  return result;
}

const liveKind = (value: unknown): "talk" | "thought" | undefined =>
  value === "talk" || value === "thought" ? value : undefined;

/** A live frame (`chief-live-v1`) as the page reads it; undefined for one it does not know. */
export function liveFrame(raw: Json): HomeLiveFrame | undefined {
  const conversation = optStr(raw.conversation);
  if (!conversation) return undefined;
  if (raw.type === "run.live") return liveSnapshot(raw);
  const run = optStr(raw.run);
  if (!run) return undefined;
  if (raw.type === "step.delta") {
    const kind = liveKind(raw.kind);
    const step = optStr(raw.step);
    const text = optStr(raw.text);
    if (!kind || !step || text === undefined || typeof raw.seq !== "number") return undefined;
    const frame: HomeLiveFrame = {
      type: "step.delta",
      conversation,
      run,
      step,
      kind,
      seq: raw.seq,
      text,
    };
    if (raw.final === true) frame.final = true;
    if (typeof raw.author === "string") frame.author = raw.author;
    return frame;
  }
  if (raw.type === "run.activity" && typeof raw.line === "string") {
    const frame: HomeLiveFrame = {
      type: "run.activity",
      conversation,
      run,
      line: raw.line,
      since: num(raw.since),
      at: num(raw.at),
    };
    if (typeof raw.author === "string") frame.author = raw.author;
    return frame;
  }
  return undefined;
}

/** A `run.live` snapshot as the page reads it. */
export function liveSnapshot(raw: Json): HomeLiveSnapshot | undefined {
  const conversation = optStr(raw.conversation);
  if (raw.type !== "run.live" || !conversation) return undefined;
  const runs: HomeLiveSnapshot["runs"] = [];
  for (const item of (raw.runs as Json[] | undefined) ?? []) {
    if (typeof item?.run !== "string") continue;
    const steps: HomeLiveSnapshot["runs"][number]["steps"] = [];
    for (const step of (item.steps as Json[] | undefined) ?? []) {
      const kind = liveKind(step?.kind);
      if (kind && typeof step.step === "string" && typeof step.text === "string")
        steps.push({
          step: step.step,
          kind,
          seq: num(step.seq),
          text: step.text,
          ...(step.final === true ? { final: true as const } : {}),
        });
    }
    const activity = item.activity as Json | undefined;
    runs.push({
      run: item.run,
      author: optStr(item.author),
      steps,
      activity:
        activity && typeof activity.line === "string"
          ? { line: activity.line, since: num(activity.since), at: num(activity.at) }
          : undefined,
    });
  }
  return { type: "run.live", conversation, runs };
}

/** A run step as the owner sends it, in the page's shape. */
export function runStep(raw: Json): HomeRunStep {
  const kind = ["talk", "thought", "tool", "note"].includes(String(raw.kind)) ? raw.kind : "note";
  const status = ["running", "done", "failed"].includes(String(raw.status)) ? raw.status : undefined;
  const tool = raw.tool as Json | undefined;
  const result: HomeRunStep = {
    id: String(raw.id),
    seq: num(raw.seq),
    at: num(raw.at),
    rev: num(raw.rev),
    kind: kind as HomeRunStep["kind"],
    attachments: ((raw.attachments as Json[] | undefined) ?? []).map((item) => ({
      hash: String(item.hash ?? ""),
      name: String(item.name ?? ""),
      mimeType: String(item.mime_type ?? ""),
      byteCount: num(item.byte_count),
      width: optNum(item.width),
      height: optNum(item.height),
      durationMs: optNum(item.duration_ms),
    })),
    links: ((raw.links as Json[] | undefined) ?? []).map((link) => ({
      label: String(link.label ?? ""),
      url: String(link.url ?? ""),
    })),
  };
  if (status) result.status = status as HomeRunStep["status"];
  if (typeof raw.text === "string") result.text = raw.text;
  if (raw.truncated === true) result.truncated = true;
  if (tool && typeof tool === "object") {
    result.tool = {
      name: String(tool.name ?? "tool"),
      kind: optStr(tool.kind),
      title: optStr(tool.title),
      input: tool.input,
      output: optStr(tool.output),
      outputTruncated: tool.output_truncated === true || undefined,
      exitCode: optNum(tool.exit_code),
      startedAt: optNum(tool.started_at),
      endedAt: optNum(tool.ended_at),
      files: ((tool.files as Json[] | undefined) ?? []).map((file) => ({
        path: String(file.path ?? ""),
        oldText: optStr(file.old_text),
        newText: optStr(file.new_text),
        added: optNum(file.added),
        removed: optNum(file.removed),
        line: optNum(file.line),
      })),
    };
  }
  return result;
}

function plain(raw: Json | undefined): string | undefined {
  if (!raw || raw.retracted_at) return undefined;
  const parts = (raw.parts as Json[] | undefined) ?? [];
  let textRaw = "";
  for (let i = 0; i < parts.length; i += 1) {
    if (i > 0) textRaw += " ";
    const item = parts[i]!;
    if (item.type === "text") textRaw += String(item.text ?? "");
  }
  const text = textRaw.trim();
  if (text) return text.slice(0, 200);
  // A message of files only previews their names (the page has no wording here).
  let filesText = "";
  let fileCount = 0;
  for (let i = 0; i < parts.length; i += 1) {
    const item = parts[i]!;
    if (item.type === "attachment") {
      if (fileCount > 0) filesText += ", ";
      filesText += String(item.name ?? "");
      fileCount += 1;
    }
  }
  return filesText.slice(0, 200);
}

export function conversation(raw: Json, me: string): HomeConversation {
  const rawParticipants = raw.participants as Json[] | undefined;
  const participants: HomeParticipant[] = [];
  let otherCount = 0;
  let onlyOther: HomeParticipant | undefined;
  if (rawParticipants) {
    for (let i = 0; i < rawParticipants.length; i += 1) {
      const entry = participant(rawParticipants[i]!);
      participants.push(entry);
      if (entry.id !== me) {
        otherCount += 1;
        if (otherCount === 1) onlyOther = entry;
      }
    }
  }
  const kind = otherCount === 1 ? (onlyOther!.chief ? "chief" : "direct") : "group";
  const cursors = (raw.read_cursors ?? {}) as Record<string, number>;
  const last = raw.last_message as Json | undefined;
  let cursor = cursors[me] ?? 0;
  if (last && last.author === me) cursor = Math.max(cursor, num(last.seq));
  const lastSeq = num(raw.last_seq);
  const result: HomeConversation = {
    id: String(raw.id),
    owner: raw.owner === "cloud" ? "cloud" : "local",
    title: String(raw.title ?? ""),
    kind,
    participants,
    lastSeq,
    rev: num(raw.rev),
    updatedAt: time(raw.updated_at),
    createdAt: time(raw.created_at),
    unread: lastSeq > cursor ? lastSeq - cursor : 0,
    mentions: 0,
    muted: false,
    // My own list state (conversation-inbox-state-v1: `conversation-list` adds it for me).
    pinned: raw.pinned === true,
  };
  if (result.pinned && typeof raw.pin_position === "number") result.pinPosition = raw.pin_position;
  if (raw.marked_unread === true) result.markedUnread = true;
  let readCursors: Record<string, { seq: number }> | undefined;
  for (const id in cursors) {
    if (!Object.hasOwn(cursors, id) || id === me) continue;
    const seq = cursors[id];
    if (typeof seq === "number" && seq > 0) {
      if (!readCursors) readCursors = {};
      readCursors[id] = { seq };
    }
  }
  if (readCursors) result.readCursors = readCursors;
  const text = plain(last);
  if (text !== undefined) result.lastText = text;
  // The last message's time orders the list even when it was deleted (a read never moves a row).
  if (last) result.lastAt = time(last.created_at);
  if (last && !last.retracted_at) {
    result.lastAuthor = String(last.author);
    const work = ((last.parts as Json[] | undefined) ?? []).find((item) => item.type === "work");
    const status = work && String(work.status);
    if (status === "running" || status === "waiting" || status === "done" || status === "failed")
      result.lastWork = status;
  }
  return result;
}

/** A local row with the facts only the owner knows (`home-inbox`): the kind (a registry Chief, a
 * later room with one person), the Chief's current name and its state (its typing and runs in
 * every conversation, not only the open one). Unread, preview and times stay the page's own: the
 * same rule, and fresher between two row reads. */
export function withHomeRow(row: HomeConversation, owned: Json): HomeConversation {
  const kind = owned.kind === "chief" ? "chief" : owned.kind === "direct" ? "direct" : "group";
  const result: HomeConversation = { ...row, kind };
  if (kind === "chief" && typeof owned.chief === "string") {
    const chief = owned.chief;
    // The Chief participant (a registry Chief may have no agent class).
    result.participants = row.participants.map((p) => (p.id === chief ? { ...p, chief: true } : p));
    if (typeof owned.name === "string" && owned.name) result.title = owned.name;
  }
  const state = owned.chief_state;
  if (state === "working" || state === "waiting" || state === "idle") result.chiefState = state;
  return result;
}

function threads(raw: unknown): HomeThreadStats[] {
  return ((raw as Json[] | undefined) ?? []).map((entry) => {
    const stats: HomeThreadStats = {
      root: String(entry.root),
      replyCount: num(entry.reply_count),
      authors: ((entry.authors as string[] | undefined) ?? []).map(String),
    };
    if (typeof entry.last_reply_seq === "number") stats.lastReplySeq = entry.last_reply_seq;
    if (entry.last_reply_at) stats.lastReplyAt = time(entry.last_reply_at);
    if (entry.status === "open" || entry.status === "resolved") stats.status = entry.status;
    if (typeof entry.title === "string") stats.title = entry.title;
    if (typeof entry.owner === "string") stats.owner = entry.owner;
    if (typeof entry.resolved_by === "string") stats.resolvedBy = entry.resolved_by;
    if (entry.resolved_at) stats.resolvedAt = time(entry.resolved_at);
    return stats;
  });
}

/** A Chief's name and role from a request (the daemon checks every limit). */
function chiefNames(params: Json): HomeChiefNames {
  const text = (field: string, max: number) => {
    const value = params[field];
    if (typeof value !== "string" || value.length > max) throw pageError("cmux.page.invalid_params", field);
    return value;
  };
  return { name: text("name", 100), role: text("role", 200) };
}

/** The owner's scheduled message (`conversation-scheduled-v1`) as the page shows it. */
function scheduledMessage(value: Json): HomeScheduled {
  const op = (value.op ?? {}) as Json;
  const parts = (op.parts as Json[] | undefined) ?? [];
  let text = "";
  let textCount = 0;
  let attachments = 0;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (part.type === "text") {
      if (textCount > 0) text += "\n";
      text += String(part.text ?? "");
      textCount += 1;
    } else {
      attachments += 1;
    }
  }
  const scheduled: HomeScheduled = {
    id: String(value.id),
    conversation: String(value.conversation),
    text,
    sendAt: num(value.send_at_ms),
    state: value.state === "failed" ? "failed" : "waiting",
    attachments,
  };
  if (typeof value.failure === "string") scheduled.failure = value.failure;
  if (typeof op.thread_root === "string") scheduled.threadRoot = op.thread_root;
  return scheduled;
}

function str(params: Json, field: string, max = 256): string {
  const value = params[field];
  if (typeof value !== "string" || !value || value.length > max) throw pageError("cmux.page.invalid_params", field);
  return value;
}

/** Serves the page namespace from the daemon; one instance per page. */
export class DaemonHomeClient implements PageClient {
  private me = LOCAL_USER;
  private nextKey = 1;
  /** The one daemon `subscribe` stream of each connection; page subscriptions share it. */
  private readonly streamStarted = new Map<DaemonSocket, Promise<void>>();
  /** Conversations whose page the page read (refetched after a lost event). */
  private readonly opened = new Set<string>();
  /** The cloud owners through this daemon (when `identify` names the capability). */
  private readonly cloud: CloudHome;
  /** Uploads that `begin` opened through the cloud lease (their later steps go there too). */
  private readonly cloudUploads = new Set<string>();
  /** Each socket's `identify` capabilities, read once. */
  private readonly capabilities = new Map<DaemonSocket, Promise<string[]>>();
  /** The local conversation owner: the build daemon itself, or the Chief home's owner. */
  private readonly local: DaemonSocket;
  /** The connections this client streams from (one, or the build daemon and the local owner). */
  private readonly sockets: DaemonSocket[];
  /** My own list state of each local conversation (pins, marks), from `conversation-list` and
   * `conversation-inbox-changed`: a snapshot or a conversation change carries none, so a summary
   * from them keeps what the list said. */
  private readonly listState = new Map<string, Json>();
  // This page's `conversation-inbox-op` calls whose event has not come back, by conversation.
  private readonly ownInboxOps = new Map<string, number>();
  /** The owner's last `home-inbox` rows by conversation id (home-inbox-v1). */
  private readonly homeRows = new Map<string, Json>();
  /** Cloud summaries the hydration read after the inbox answered (sent on the events stream). */
  private readonly cloudListeners = new Set<(conversation: HomeConversation) => void>();
  /** Cloud participants a head named for the first time: their pictures are asked again. */
  private readonly peopleListeners = new Set<(participants: string[]) => void>();

  /** Starts each connection's daemon stream once (a page resubscribe adds a listener only). */
  private startStream(): Promise<void> {
    return Promise.all(this.sockets.map((socket) => this.startSocketStream(socket))).then(() => undefined);
  }

  private startSocketStream(socket: DaemonSocket): Promise<void> {
    let started = this.streamStarted.get(socket);
    if (!started) {
      started = (async () => {
        await socket.request("set-client-info", {
          name: "cmux page: home-channels",
          capabilities: [
            "conversation-draft-events-v1",
            RUNS_CAPABILITY,
            RUN_ANSWERS_CAPABILITY,
            AVATARS_CAPABILITY,
            LIVE_CAPABILITY,
            CLOUD_TYPING_CAPABILITY,
            CLOUD_PRESENCE_CAPABILITY,
          ],
        });
        await socket.request("subscribe");
      })().catch((error) => {
        this.streamStarted.delete(socket);
        throw error;
      });
      this.streamStarted.set(socket, started);
    }
    return started;
  }

  /** `daemon`: the build daemon (Cloud, and local conversations unless `local` is given). */
  constructor(
    private readonly daemon: DaemonSocket,
    local?: DaemonSocket,
  ) {
    this.local = local ?? daemon;
    this.sockets = this.local === daemon ? [daemon] : [daemon, this.local];
    this.cloud = new CloudHome(
      daemon,
      conversation,
      (summary) => {
        for (const listener of this.cloudListeners) listener(summary);
      },
      (participants) => {
        for (const listener of this.peopleListeners) listener(participants);
      },
    );
    this.people = new DaemonPeople(
      this.local,
      () => this.me,
      (capability) => this.capable(capability),
    );
  }

  /** People and Chiefs on the local owner (the sheets' directory, starts, invites, Chief records). */
  private readonly people: DaemonPeople;

  /** A local owner summary as the page's row, with my list state (kept when the summary has none). */
  private localRow(raw: Json): HomeConversation {
    const id = String(raw.id);
    let row: HomeConversation;
    if ("pinned" in raw || "marked_unread" in raw) {
      this.listState.set(id, {
        pinned: raw.pinned,
        pin_position: raw.pin_position,
        marked_unread: raw.marked_unread,
      });
      row = conversation(raw, this.me);
    } else row = conversation({ ...raw, ...this.listState.get(id) }, this.me);
    const owned = this.homeRows.get(id);
    return owned ? withHomeRow(row, owned) : row;
  }

  private capable(capability: string, socket: DaemonSocket = this.local): Promise<boolean> {
    let list = this.capabilities.get(socket);
    if (!list) {
      list = socket
        .request<{ capabilities?: string[] }>("identify")
        .then((identity) => identity.capabilities ?? [])
        .catch(() => []);
      this.capabilities.set(socket, list);
    }
    return list.then((names) => names.includes(capability));
  }

  /** Whether this daemon serves the cloud owners to a page (an older one does not: local only). */
  private cloudReady(): Promise<boolean> {
    return this.capable(WS_CLOUD_CAPABILITY, this.daemon);
  }

  async call<R>(op: string, rawParams: unknown, options?: PageCallOptions): Promise<R> {
    const params = (rawParams ?? {}) as Json;
    try {
      return (await this.dispatch(op, params, options)) as R;
    } catch (error) {
      if (error instanceof Error && (error as DaemonError).code !== undefined && error.name === "DaemonError") {
        const code = (error as DaemonError).code;
        if (code === "conversation_rejected") throw pageError("cmux.page.invalid_params", error.message);
        if (code === "disconnected") throw pageError("cmux.page.unavailable", "the cmux instance is offline", true);
        // The app signed out (or switched accounts): the cloud inbox is listed again.
        if (code === "cloud_signed_out") this.cloud.reset();
        throw pageError(`cmux.home.${code}`, error.message);
      }
      throw error;
    }
  }

  private key(params: Json, options?: PageCallOptions): string {
    const key = (params.idempotencyKey as string | undefined) ?? options?.opid;
    return key ?? `page-${Date.now().toString(36)}-${this.nextKey++}`;
  }

  private async submit(conversationId: string, key: string, op: Json): Promise<Json> {
    if (this.cloud.owns(conversationId)) {
      const sent = await this.cloud.op(conversationId, key, op);
      return { rev: num(sent.rev), replayed: sent.replayed === true, conversation: conversationId };
    }
    const result = await this.local.request("conversation-op", {
      conversation: conversationId,
      idempotency_key: key,
      op,
    });
    return {
      rev: num(result.rev),
      replayed: result.replayed === true,
      conversation: conversationId,
    };
  }

  /** The owner keeps small text inline. Larger text is an ordinary downloadable attachment,
   * uploaded in slices before its message is committed (also on edit and retry). */
  private async textParts(conversation: string, text: string, options?: PageCallOptions): Promise<Json[]> {
    options?.signal?.throwIfAborted();
    if (!text) return [];
    // UTF-8 takes at most three bytes per UTF-16 code unit. Most drafts need no byte index.
    if (text.length <= INLINE_TEXT_BYTES / 3) return [{ type: "text", text }];
    const source = new TextUpload(text);
    if (source.size <= INLINE_TEXT_BYTES) return [{ type: "text", text }];
    const attachment = await new AttachmentService(this).uploadText(conversation, source, () => {}, options?.signal);
    options?.signal?.throwIfAborted();
    return [wireAttachment(attachment)];
  }

  /** A child key stays stable across reconnects/retries and fits even when the caller's key is
   * already 128 bytes. The first message keeps the original key for the optimistic row. */
  private async groupKey(key: string, index: number): Promise<string> {
    if (index === 0) return key;
    const digest = await crypto.subtle.digest("SHA-256", utf8Encoder.encode(key));
    const bytes = new Uint8Array(digest);
    let hash = "";
    for (let i = 0; i < bytes.length; i += 1) {
      const b = bytes[i]!;
      hash += b < 16 ? `0${b.toString(16)}` : b.toString(16);
    }
    return `home-${hash}-${index}`;
  }

  /** A read of the conversation's owner: the local one, or a cloud owner through the daemon. */
  private read(cmd: string, id: string, params: Json): Promise<Json> {
    if (this.cloud.owns(id)) return this.cloud.read(`cloud-${cmd}`, params);
    return this.local.request(cmd, params);
  }

  private async dispatch(op: string, params: Json, options?: PageCallOptions): Promise<unknown> {
    switch (op) {
      case HomeOps.inbox: {
        const list = await this.local.request<{ conversations: Json[] }>("conversation-list");
        const summaries = list.conversations ?? [];
        let mine: Json | undefined;
        for (let i = 0; i < summaries.length && !mine; i += 1) {
          const plist = summaries[i]!.participants as Json[] | undefined;
          if (!plist) continue;
          for (let j = 0; j < plist.length; j += 1) {
            if (plist[j]!.id === LOCAL_USER) {
              mine = plist[j]!;
              break;
            }
          }
        }
        const me = mine ? participant(mine) : { id: LOCAL_USER, kind: "human" as const, name: "You", chief: false };
        this.me = me.id;
        // The owner's rows for the local conversations (an older daemon: the page projects them).
        this.homeRows.clear();
        if (await this.capable(HOME_INBOX_CAPABILITY)) {
          // A failed read keeps the page's own projection, never an empty list.
          const home = await this.local.request<{ me?: string; rows?: Json[] }>("home-inbox").catch(() => undefined);
          if (home && home.me === this.me) for (const row of home.rows ?? []) this.homeRows.set(String(row.id), row);
        }
        // The person's Cloud inbox through the same daemon; a Cloud failure never hides the local one,
        // nor the last good Cloud rows: it is said with its reason (`cloudError`), never as signed out.
        let cloud: HomeConversation[];
        let cloudError: string | undefined;
        try {
          cloud = await this.cloud.inbox(await this.cloudReady());
          cloudError = this.cloud.failure() ?? undefined;
        } catch (error) {
          cloud = this.cloud.rows();
          cloudError = cloudReason(error);
          console.warn(`[home-channels] Cloud inbox read failed: ${cloudError}`);
        }
        const conversations: HomeConversation[] = [];
        let maxRev = 0;
        for (let i = 0; i < summaries.length; i += 1) {
          const entry = summaries[i]!;
          conversations.push(this.localRow(entry));
          const rev = num(entry.rev);
          if (rev > maxRev) maxRev = rev;
        }
        for (let i = 0; i < cloud.length; i += 1) conversations.push(cloud[i]!);
        return {
          me,
          conversations,
          rev: maxRev,
          inboxState: await this.capable(INBOX_STATE_CAPABILITY),
          ...(cloudError ? { cloudError } : {}),
        };
      }
      case HomeOps.page: {
        this.opened.add(str(params, "conversation"));
        const page = await this.read("conversation-snapshot", str(params, "conversation"), {
          conversation: str(params, "conversation"),
          tail: bounded(params.tail, 100),
        });
        const id = str(params, "conversation");
        return {
          conversation: this.cloud.summary(id) ?? this.localRow(page.conversation as Json),
          messages: ((page.messages as Json[]) ?? []).map(message),
          threads: threads(page.threads),
        };
      }
      case HomeOps.history: {
        const page = await this.read("conversation-history", str(params, "conversation"), {
          conversation: str(params, "conversation"),
          before_seq: num(params.beforeSeq),
          limit: bounded(params.limit, 100),
        });
        return {
          messages: ((page.messages as Json[]) ?? []).map(message),
          threads: threads(page.threads),
        };
      }
      case HomeOps.thread: {
        const page = await this.read("conversation-thread", str(params, "conversation"), {
          conversation: str(params, "conversation"),
          root: str(params, "root"),
          after_seq: Math.max(0, num(params.afterSeq)),
          limit: bounded(params.limit, 100),
        });
        return {
          root: message(page.root as Json),
          replies: ((page.replies as Json[]) ?? []).map(message),
          hasMore: page.has_more === true,
          thread: threads([page.thread])[0],
        };
      }
      case HomeOps.resolveLink: {
        // Local only; Cloud conversation links are a later read (DESIGN.md G4).
        const resolved = await this.local.request<Json>("conversation-link-resolve", {
          url: str(params, "url", 512),
        });
        const result: HomeResolvedLink = {
          conversation: String((resolved.conversation as Json).id),
          path: ((resolved.path as unknown[]) ?? []).map(String),
        };
        if (resolved.message) result.message = message(resolved.message as Json);
        if (typeof resolved.thread_root === "string") result.threadRoot = resolved.thread_root;
        return result;
      }
      case HomeOps.search: {
        const found = await this.local.request<{ hits: Json[] }>("conversation-search", {
          query: str(params, "query", 200),
          limit: Math.min(bounded(params.limit, 20), 50),
        });
        return {
          hits: (found.hits ?? []).map((hit) => ({
            conversation: String(hit.conversation),
            message: {
              id: String(hit.message_id),
              conversation: String(hit.conversation),
              seq: num(hit.seq),
              author: String(hit.author),
              createdAt: time(hit.created_at),
              retracted: false,
              parts: [{ type: "text", text: String(hit.snippet ?? ""), mentions: [] }],
              reactions: [],
            } satisfies HomeMessage,
          })),
        };
      }
      case HomeOps.view: {
        const id = str(params, "conversation");
        // Only the Cloud owner has viewing presence; an older daemon has no command for it.
        if (!this.cloud.owns(id) || !(await this.capable(CLOUD_PRESENCE_CAPABILITY, this.daemon)))
          return { sent: false };
        return { sent: await this.cloud.presence(id, params.viewing === true) };
      }
      case HomeOps.read:
        return this.submit(str(params, "conversation"), this.key(params, options), {
          kind: "read_cursor.set",
          seq: Math.max(0, num(params.seq)),
        });
      case HomeOps.send: {
        const text = String(params.text ?? "").trim();
        const files = Array.isArray(params.attachments) ? params.attachments.map(wireAttachment) : [];
        if (!text && files.length === 0) throw pageError("cmux.page.invalid_params", "text");
        const conversation = str(params, "conversation");
        const key = this.key(params, options);
        const textParts = await this.textParts(conversation, text, options);
        let result: Json = {};
        for (const [index, group] of messageGroups(text, files).entries()) {
          options?.signal?.throwIfAborted();
          const groupKey = await this.groupKey(key, index);
          const parts = [...(index === 0 ? textParts : []), ...group.files];
          const send: Json = { kind: "message.send", client_msg_id: groupKey, parts };
          if (typeof params.threadRoot === "string" && params.threadRoot) send.thread_root = params.threadRoot;
          // The reply's parent at any depth (conversation-tree-v1): the owner keeps the top root.
          if (typeof params.replyTo === "string" && params.replyTo)
            send.reply_to = { message_id: params.replyTo, part_index: 0 };
          result = await this.submit(conversation, groupKey, send);
        }
        return result;
      }
      case HomeOps.react: {
        const value = str(params, "value", 32);
        const tapback = typeof params.tapback === "string" ? params.tapback : undefined;
        return this.submit(str(params, "conversation"), this.key(params, options), {
          kind: params.remove === true ? "reaction.remove" : "reaction.add",
          message_id: str(params, "message"),
          part_index: Math.max(0, num(params.partIndex)),
          reaction: tapback ? { tapback } : { emoji: value },
        });
      }
      case HomeOps.edit: {
        const text = String(params.text ?? "").trim();
        if (!text) throw pageError("cmux.page.invalid_params", "text");
        const conversation = str(params, "conversation");
        return this.submit(conversation, this.key(params, options), {
          kind: "message.edit",
          message_id: str(params, "message"),
          parts: await this.textParts(conversation, text, options),
        });
      }
      case HomeOps.retract:
        return this.submit(str(params, "conversation"), this.key(params, options), {
          kind: "message.retract",
          message_id: str(params, "message"),
        });
      case HomeOps.updateThread: {
        // conversation-thread-objects-v1: same op on the local owner and, via the daemon proxy, a Cloud owner.
        // Empty title or owner clears it.
        const update: Json = { kind: "thread.update", root: str(params, "root") };
        if (typeof params.title === "string") update.title = params.title;
        if (params.status === "open" || params.status === "resolved") update.status = params.status;
        if (typeof params.owner === "string") update.owner = params.owner;
        if (Object.keys(update).length === 2) throw pageError("cmux.page.invalid_params", "thread");
        // An older daemon has no thread objects: say so instead of a malformed-op error.
        const owner = this.cloud.owns(str(params, "conversation")) ? this.daemon : this.local;
        if (!(await this.capable(THREAD_OBJECTS_CAPABILITY, owner)))
          throw pageError("cmux.page.unavailable", "this cmux instance has no thread objects");
        return this.submit(str(params, "conversation"), this.key(params, options), update);
      }
      case HomeOps.pin: {
        const pinned = params.pinned === true;
        // The pin time orders my pins across both owners (one merged list); a drag gives its own.
        const position =
          typeof params.position === "number" && Number.isSafeInteger(params.position) && params.position >= 0
            ? params.position
            : Date.now();
        const op: Json = pinned ? { kind: "inbox.pin", pinned, position } : { kind: "inbox.pin", pinned };
        return this.inboxOp(str(params, "conversation"), this.key(params, options), op);
      }
      case HomeOps.markUnread:
        return this.inboxOp(str(params, "conversation"), this.key(params, options), {
          kind: "inbox.mark_unread",
          unread: params.unread === true,
        });
      case HomeOps.runs: {
        const id = str(params, "conversation");
        if (this.cloud.owns(id)) return this.cloudRuns(id, params);
        if (!(await this.capable(RUNS_CAPABILITY))) return { runs: [], hasMore: false };
        const turns = ((params.turns as unknown[] | undefined) ?? []).filter(
          (turn): turn is string => typeof turn === "string" && turn.length > 0 && turn.length <= 128,
        );
        const answers = ((params.answers as unknown[] | undefined) ?? []).filter(
          (answer): answer is string => typeof answer === "string" && answer.length > 0 && answer.length <= 128,
        );
        const request: Json = { conversation: id };
        if (answers.length > 0) {
          if (!(await this.capable(RUN_ANSWERS_CAPABILITY))) return { runs: [], hasMore: false };
          request.answers = answers.slice(0, 200);
        } else if (turns.length > 0) request.turns = turns.slice(0, 200);
        else {
          request.limit = Math.min(bounded(params.limit, 50), 200);
          if (typeof params.beforeStartedAt === "number" && Number.isFinite(params.beforeStartedAt))
            request.before_started_at = Math.max(0, Math.floor(params.beforeStartedAt));
        }
        const found = await this.read("conversation-runs", id, request);
        return {
          runs: ((found.runs as Json[] | undefined) ?? []).map(run),
          hasMore: found.has_more === true,
          answersComplete: answers.length > 0 && found.has_more !== true,
        };
      }
      case HomeOps.live: {
        const id = str(params, "conversation");
        // A Cloud owner answers `run.live.get` on the conversation's socket: a live event.
        if (this.cloud.owns(id)) {
          if (await this.capable(CLOUD_LIVE_CAPABILITY, this.daemon))
            await this.daemon.request("cloud-conversation-live", { conversation: id });
          return null;
        }
        if (!(await this.capable(LIVE_CAPABILITY))) return null;
        return liveSnapshot(await this.read("conversation-live", id, { conversation: id })) ?? null;
      }
      case HomeOps.avatar: {
        const id = str(params, "participant", 80);
        // Cloud answers another participant's picture only with a conversation both are in.
        const via = this.cloud.conversationWith(id);
        const fromCloud = async () =>
          (await this.capable(AVATARS_CAPABILITY, this.daemon))
            ? await this.cloud.read<Json>(
                "cloud-participant-avatar-get",
                via ? { participant_id: id, conversation: via } : { participant_id: id },
              )
            : null;
        // A Cloud person or Chief is known here only once a Cloud conversation naming them was read
        // (the list renders first), so a picture the local owner does not have is asked of Cloud too.
        const known = via !== undefined;
        // A refused Cloud read (not shared, not found) is no picture, kept like one.
        let found: Json | null = known
          ? await fromCloud().catch(() => null)
          : (await this.capable(AVATARS_CAPABILITY, this.local))
            ? await this.local.operation<Json>("participant.avatar.get", {
                machine: "current",
                session: "current",
                participant_id: id,
              })
            : null;
        if (!found?.avatar && id !== LOCAL_USER && !known) {
          found = (await fromCloud().catch(() => null)) ?? found;
        }
        const avatar = (found?.avatar ?? null) as Json | null;
        return {
          avatar: avatar
            ? {
                sha256: String(avatar.sha256),
                mediaType: String(avatar.media_type),
                data: String(avatar.data),
              }
            : null,
        };
      }
      case HomeOps.run: {
        const id = str(params, "conversation");
        // A Cloud Chief's run is read from its brain by agent, steps after a seq (no revisions).
        const page = this.cloud.owns(id)
          ? await this.cloud.read("cloud-conversation-run", {
              conversation: id,
              agent: str(params, "agent", 128),
              run: str(params, "run", 128),
              after_seq: Math.max(0, num(params.afterSeq)),
            })
          : await this.read("conversation-run", id, {
              conversation: id,
              run: str(params, "run", 128),
              after_rev: Math.max(0, num(params.afterRev)),
            });
        return {
          run: run(page.run as Json),
          steps: ((page.steps as Json[] | undefined) ?? []).map(runStep),
          hasMore: page.has_more === true,
        };
      }
      case HomeOps.createGroup:
        return this.createGroup(params, options);
      case HomeOps.capabilities:
        // New messages and invites are the local owner's (`conversation-create`, `participants.add`).
        return {
          start: true,
          invite: true,
          chiefs: await this.people.managesChiefs(),
          chiefWork: await this.capable("chief-work-v1"),
          sendLater: await this.capable(SCHEDULED_CAPABILITY, this.local),
        };
      case HomeOps.scheduled: {
        const id = str(params, "conversation");
        // Only the local owner keeps a Send Later queue; an older one has none.
        if (this.cloud.owns(id) || !(await this.capable(SCHEDULED_CAPABILITY, this.local))) return { scheduled: [] };
        const list = await this.local.request<Json>("conversation-scheduled-list", { conversation: id });
        return { scheduled: ((list.scheduled as Json[] | undefined) ?? []).map(scheduledMessage) };
      }
      case HomeOps.schedule:
        return this.scheduleOp(params, options);
      case HomeOps.chiefWork:
        // The owner resolves this Chief and scopes the inventory; the page never requests a
        // machine-wide session/process list. Unsupported owners fail rather than invent an empty list.
        if (!(await this.capable("chief-work-v1")))
          throw pageError("cmux.page.unavailable", "Chief work is unavailable on this owner");
        return this.local.request("chief-work", { chief: params.chief });
      case HomeOps.paletteRank: {
        const request = {
          entries: Array.isArray(params.entries) ? (params.entries as PaletteRankEntry[]) : [],
          query: typeof params.query === "string" ? params.query : "",
          keepsSectionOrder: params.keepsSectionOrder === true,
        };
        // A daemon from before palette-rank-v1 has no ranker to ask: the plain substring filter.
        if (!(await this.capable(PALETTE_RANK_CAPABILITY))) return fixtureRank(request);
        // Every row, in as many requests as the daemon's caps need; a v1 daemon keeps its own caps.
        const contract = (await this.capable(PALETTE_RANK_V2_CAPABILITY)) ? PALETTE_RANK_V2 : PALETTE_RANK_V1;
        return rankPalette(
          request,
          (batch) =>
            this.local.operation<PaletteRankBatchReply>("palette.rank", {
              machine: "current",
              session: "current",
              ...batch,
            }),
          contract,
        );
      }
      case HomeOps.directory:
        return { people: await this.people.directory(participant) };
      case HomeOps.startConversation: {
        const ids = Array.isArray(params.participants)
          ? params.participants.filter((id) => typeof id === "string")
          : [];
        const title = typeof params.title === "string" ? params.title.slice(0, 200) : "";
        return {
          conversation: await this.people.start(ids as string[], title, this.key(params, options)),
        };
      }
      case HomeOps.invite: {
        const id = str(params, "conversation");
        if (this.cloud.owns(id))
          throw pageError("cmux.page.unavailable", "invites to cloud conversations are not here yet");
        const ids = Array.isArray(params.participants) ? params.participants.filter((p) => typeof p === "string") : [];
        await this.people.invite(id, ids as string[], this.key(params, options));
        return { conversation: id };
      }
      case HomeOps.chiefs:
        return { chiefs: await this.people.chiefs() };
      case HomeOps.chiefUpdate:
        return {
          chief: await this.people.renameChief(str(params, "chief", 64), chiefNames(params), this.key(params, options)),
        };
      case HomeOps.chiefAvatarSet:
        return {
          chief: await this.people.setChiefAvatar(
            str(params, "chief", 64),
            params.clear === true
              ? null
              : { mediaType: str(params, "mediaType", 32), data: str(params, "data", 1_500_000) },
            this.key(params, options),
          ),
        };
      case HomeOps.chiefAvatar:
        return { avatar: await this.people.chiefAvatar(str(params, "chief", 64)) };
      case HomeOps.attachmentSupport:
        return {
          local: await this.capable(WS_ATTACHMENTS_CAPABILITY),
          cloud: (await this.cloudReady()) && (await this.capable(CLOUD_ATTACHMENTS_CAPABILITY, this.daemon)),
        };
      case HomeOps.attachmentUpload:
        return this.attachmentUpload(params);
      case HomeOps.attachmentRead: {
        const id = str(params, "conversation");
        const read: Json = { conversation: id, hash: str(params, "hash", 64) };
        if (typeof params.variant === "string") read.variant = params.variant;
        if (typeof params.offset === "number") read.offset = params.offset;
        if (typeof params.length === "number") read.length = params.length;
        const bytes = await this.attachmentSocket(id).request<Json>(this.attachmentCommand(id, "read"), read);
        return {
          mimeType: String(bytes.mime_type ?? ""),
          byteCount: num(bytes.byte_count),
          offset: num(bytes.offset),
          data: String(bytes.data ?? ""),
          eof: bytes.eof === true,
        };
      }
      case HomeOps.attachmentUrl: {
        const id = str(params, "conversation");
        const request: Json = { conversation: id, hash: str(params, "hash", 64) };
        if (typeof params.variant === "string") request.variant = params.variant;
        if (typeof params.name === "string" && params.name) request.name = params.name;
        const socket = this.attachmentSocket(id);
        const link = await socket.request<Json>(this.attachmentCommand(id, "link"), request);
        // The link is a path on that owner connection's own listener: its origin.
        const base = socket.url.replace(/^ws/, "http");
        return {
          url: new URL(String(link.path), base).toString(),
          expiresInMs: num(link.expires_in_ms),
        };
      }
      default:
        throw pageError("cmux.protocol.unknown_op", op);
    }
  }

  /** My own list state of one conversation, on its owner: the local owner keeps it beside the
   * conversation, a Cloud owner in my UserDO inbox (through the daemon). */
  /** One change of my Send Later queue (`HomeScheduleChange`) on the local owner. */
  private async scheduleOp(params: Json, options: PageCallOptions | undefined): Promise<unknown> {
    if (!(await this.capable(SCHEDULED_CAPABILITY, this.local)))
      throw pageError("cmux.page.unavailable", "this cmux instance has no Send Later");
    const sendAt = (field: string): number => {
      const value = params[field];
      if (typeof value !== "number" || !Number.isFinite(value)) throw pageError("cmux.page.invalid_params", field);
      return Math.round(value);
    };
    let op: Json;
    switch (params.kind) {
      case "create": {
        const conversation = str(params, "conversation");
        if (this.cloud.owns(conversation))
          throw pageError("cmux.page.unavailable", "Send Later is for conversations on this Mac");
        const text = String(params.text ?? "").trim();
        const files = Array.isArray(params.attachments) ? params.attachments.map(wireAttachment) : [];
        if (files.length > 10) throw pageError("cmux.page.invalid_params", "attachments");
        if ((!text && files.length === 0) || text.length > 40_000) throw pageError("cmux.page.invalid_params", "text");
        const send: Json = {
          kind: "message.send",
          client_msg_id: this.key(params, options),
          parts: [...(text ? [{ type: "text", text }] : []), ...files],
        };
        if (typeof params.threadRoot === "string" && params.threadRoot) send.thread_root = params.threadRoot;
        if (typeof params.replyTo === "string" && params.replyTo)
          send.reply_to = { message_id: params.replyTo, part_index: 0 };
        op = { kind: "scheduled.create", conversation, send_at_ms: sendAt("sendAt"), send };
        break;
      }
      case "update": {
        op = { kind: "scheduled.update", id: str(params, "id") };
        if (params.sendAt !== undefined) op.send_at_ms = sendAt("sendAt");
        if (typeof params.text === "string") {
          const text = params.text.trim();
          if (!text || text.length > 40_000) throw pageError("cmux.page.invalid_params", "text");
          // New text replaces the text only: the message keeps its files.
          const list = await this.local.request<Json>("conversation-scheduled-list", {});
          const held = ((list.scheduled as Json[] | undefined) ?? []).find((entry) => entry.id === op.id);
          const parts = ((held?.op as Json | undefined)?.parts as Json[] | undefined) ?? [];
          op.parts = [{ type: "text", text }, ...parts.filter((part) => part.type !== "text")];
        }
        break;
      }
      case "cancel":
        op = { kind: "scheduled.cancel", id: str(params, "id") };
        break;
      case "sendNow":
        op = { kind: "scheduled.send_now", id: str(params, "id") };
        break;
      default:
        throw pageError("cmux.page.invalid_params", "kind");
    }
    const reply = await this.local.request<Json>("conversation-scheduled-op", { op });
    return reply.scheduled ? { scheduled: scheduledMessage(reply.scheduled as Json) } : {};
  }

  private async inboxOp(conversationId: string, key: string, op: Json): Promise<unknown> {
    const owner = this.cloud.owns(conversationId) ? this.daemon : this.local;
    if (!(await this.capable(INBOX_STATE_CAPABILITY, owner)))
      throw pageError("cmux.page.unavailable", "this cmux instance keeps no pins");
    if (this.cloud.owns(conversationId)) {
      await this.daemon.request("cloud-inbox-op", {
        conversation: conversationId,
        idempotency_key: key,
        op,
      });
      return { conversation: conversationId };
    }
    // What the list state will be, at once: a conversation change that lands before the owner's
    // answer keeps it (the page shows it already); a refusal puts the old state back.
    const before = this.listState.get(conversationId);
    const next: Json = { ...before };
    if (op.kind === "inbox.pin") {
      next.pinned = op.pinned === true;
      next.pin_position = op.pinned === true ? (op.position ?? before?.pin_position) : undefined;
    } else next.marked_unread = op.unread === true;
    this.listState.set(conversationId, next);
    this.ownInboxOps.set(conversationId, (this.ownInboxOps.get(conversationId) ?? 0) + 1);
    try {
      const state = await this.local.request<Json>("conversation-inbox-op", {
        conversation: conversationId,
        op,
      });
      this.listState.set(conversationId, {
        pinned: state.pinned,
        pin_position: state.pin_position,
        marked_unread: state.marked_unread,
      });
    } catch (error) {
      // A refused op sends no event.
      const own = this.ownInboxOps.get(conversationId) ?? 0;
      if (own > 1) this.ownInboxOps.set(conversationId, own - 1);
      else this.ownInboxOps.delete(conversationId);
      if (this.listState.get(conversationId) === next) {
        if (before) this.listState.set(conversationId, before);
        else this.listState.delete(conversationId);
      }
      throw error;
    }
    return { conversation: conversationId };
  }

  /** The command of one attachment step for the conversation's owner: the local owner's, or the
   * same command through the daemon's cloud lease (`cloud-attachments-v1`). */
  private attachmentCommand(conversationId: string, step: "upload" | "read" | "link"): string {
    return `${this.cloud.owns(conversationId) ? "cloud" : "conversation"}-attachment-${step}`;
  }

  /** The connection that serves a conversation's attachments: the local owner, or the daemon with
   * the cloud lease. */
  private attachmentSocket(conversationId: string): DaemonSocket {
    return this.cloud.owns(conversationId) ? this.daemon : this.local;
  }

  /** One upload step (`*-attachment-upload`), fields as the owner names them. A step after `begin`
   * names only its upload, which keeps the owner its `begin` chose. */
  private async attachmentUpload(params: Json): Promise<unknown> {
    const op = str(params, "op", 16);
    if (!UPLOAD_STEPS.has(op)) throw pageError("cmux.page.invalid_params", "op");
    const upload = typeof params.upload === "string" ? params.upload : "";
    const cloud = op === "begin" ? this.cloud.owns(str(params, "conversation")) : this.cloudUploads.has(upload);
    const request: Json = { op };
    for (const field of [
      "conversation",
      "sha256",
      "byte_count",
      "mime_type",
      "name",
      "width",
      "height",
      "duration_ms",
      "poster",
      "preview",
      "upload",
      "piece",
      "offset",
      "data",
    ])
      if (params[field] !== undefined) request[field] = params[field];
    const reply = cloud
      ? await this.daemon.request<Json>("cloud-attachment-upload", request)
      : await this.local.request<Json>("conversation-attachment-upload", request);
    if (op === "begin" && cloud && typeof reply.upload === "string") this.cloudUploads.add(reply.upload);
    if (op === "commit" || op === "cancel") this.cloudUploads.delete(upload);
    return reply;
  }

  /** A Cloud conversation's runs: each Chief of it keeps its own (the Cloud brain's reads, by
   * agent), merged newest first. A daemon without the proxy answers nothing. */
  private async cloudRuns(id: string, params: Json): Promise<{ runs: HomeRun[]; hasMore: boolean }> {
    // The brain lists newest first only; a read by reply keys finds nothing more.
    if (
      !(await this.capable(CLOUD_RUNS_CAPABILITY, this.daemon)) ||
      Array.isArray(params.turns) ||
      Array.isArray(params.answers)
    )
      return { runs: [], hasMore: false };
    const summaryParticipants = this.cloud.summary(id)?.participants;
    const agents: string[] = [];
    if (summaryParticipants) {
      for (let i = 0; i < summaryParticipants.length && agents.length < 8; i += 1) {
        const entry = summaryParticipants[i]!;
        if (entry.kind === "agent") agents.push(entry.id);
      }
    }
    const limit = Math.min(bounded(params.limit, 20), 100);
    const beforeStartedAt =
      typeof params.beforeStartedAt === "number" && Number.isFinite(params.beforeStartedAt)
        ? Math.max(0, Math.floor(params.beforeStartedAt))
        : undefined;
    // Fetch owner pages wide enough to include timestamp ties at the global boundary.
    const ownerLimit = Math.max(limit, 100);
    const lists = await Promise.all(
      agents.map((agent) =>
        this.cloud
          .read("cloud-conversation-runs", {
            conversation: id,
            agent,
            limit: ownerLimit,
            ...(beforeStartedAt === undefined ? {} : { before_started_at: beforeStartedAt }),
          })
          .then((found) => ({
            runs: ((found.runs as Json[] | undefined) ?? []).map(run),
            hasMore: found.has_more === true,
          }))
          .catch(() => ({ runs: [] as HomeRun[], hasMore: false })),
      ),
    );
    const merged: HomeRun[] = [];
    for (let i = 0; i < lists.length; i += 1) {
      const listRuns = lists[i]!.runs;
      for (let j = 0; j < listRuns.length; j += 1) merged.push(listRuns[j]!);
    }
    merged.sort((a, b) => b.startedAt - a.startedAt);
    // Keep every run tied at the page boundary. The cursor is timestamp-only and strict, so
    // dropping one of those ties would make it unreachable on the next request.
    const boundary = merged[limit - 1]?.startedAt;
    let page = merged;
    if (boundary !== undefined) {
      let end = limit;
      while (end < merged.length && merged[end]!.startedAt >= boundary) end += 1;
      if (end < merged.length) page = merged.slice(0, end);
    }
    // Each agent is paged independently. Merge one global page for Home client and preserve
    // either upstream cursor as `hasMore`; the next `before_started_at` request advances every
    // agent together, so no owner is treated as complete early.
    return {
      runs: page,
      hasMore: lists.some((list) => list.hasMore) || page.length < merged.length,
    };
  }

  /** A channel of the local user and known local participants (the Chief when none is named);
   * the same rule as the app's local owner (DaemonHomeSource+Create). */
  private async createGroup(params: Json, options?: PageCallOptions): Promise<unknown> {
    const title = str(params, "title", 80).trim();
    if (!title) throw pageError("cmux.page.invalid_params", "title");
    const ids = ((params.participants as unknown[]) ?? []).filter((id): id is string => typeof id === "string" && !!id);
    const list = await this.local.request<{ conversations: Json[] }>("conversation-list");
    const known = new Map<string, Json>([[CHIEF.id, CHIEF]]);
    for (const summary of list.conversations ?? [])
      for (const entry of (summary.participants as Json[]) ?? [])
        if (!known.has(String(entry.id))) known.set(String(entry.id), entry);
    const members: Json[] = [known.get(this.me) ?? { id: this.me, kind: "human", display_name: "You" }];
    for (const id of ids.length ? ids : [CHIEF.id]) {
      if (id === this.me || members.some((entry) => entry.id === id)) continue;
      const entry = known.get(id);
      if (!entry) throw pageError("cmux.page.invalid_params", "unknown_participant");
      members.push(entry);
    }
    const created = await this.local.request("conversation-create", {
      idempotency_key: this.key(params, options),
      title,
      participants: members,
    });
    return {
      rev: 0,
      replayed: created.replayed === true,
      conversation: String((created.conversation as Json).id),
    };
  }

  async subscribe<E>(stream: string, onEvent: (data: E, seq: number) => void): Promise<() => void> {
    if (stream === PAGE_CONNECTION) {
      // The page's link to its owners: these daemon connections (losing either is offline).
      queueMicrotask(() => onEvent({ connected: true } as E, 1));
      const offs = this.sockets.map((socket) => socket.onClose(() => onEvent({ connected: false } as E, 2)));
      return () => offs.forEach((off) => off());
    }
    if (stream !== HomeOps.events) throw pageError("cmux.protocol.unknown_op", stream);
    let seq = 0;
    let pending: HomeEventBatch | null = null;
    // One batch per microtask turn: a burst of daemon events costs one page update.
    const deliver = (patch: (batch: HomeEventBatch) => void) => {
      const first = pending === null;
      pending ??= {};
      patch(pending);
      if (first)
        queueMicrotask(() => {
          const batch = pending;
          pending = null;
          if (batch) onEvent(batch as E, ++seq);
        });
    };
    const offCloud = (() => {
      const listener = (summary: HomeConversation) => deliver((batch) => (batch.conversations ??= []).push(summary));
      const people = (participants: string[]) => deliver((batch) => (batch.avatars ??= []).push(...participants));
      this.cloudListeners.add(listener);
      this.peopleListeners.add(people);
      return () => {
        this.cloudListeners.delete(listener);
        this.peopleListeners.delete(people);
      };
    })();
    // Cloud events come from the build daemon, local conversation events from the local owner
    // (the same socket unless the Chief home's owner serves the local conversations).
    const onSocketEvent = (socket: DaemonSocket) => (event: Json) => {
      const fromCloud = socket === this.daemon;
      const fromLocal = socket === this.local;
      const cloud =
        fromCloud && typeof event.event === "string" && event.event.startsWith("cloud-")
          ? this.cloud.event(event)
          : null;
      if (cloud) {
        deliver((batch) => {
          if (cloud.message) (batch.messages ??= []).push(message(cloud.message));
          if (cloud.conversation) (batch.conversations ??= []).push(cloud.conversation);
          if (cloud.conversations?.length) (batch.conversations ??= []).push(...cloud.conversations);
          if (cloud.removed?.length) (batch.removed ??= []).push(...cloud.removed);
          if (cloud.stale) (batch.stale ??= []).push(cloud.stale);
          if (cloud.inboxStale) batch.inboxStale = true;
          if (cloud.typing) (batch.typing ??= []).push(cloud.typing);
          if (cloud.presence) (batch.presence ??= []).push(cloud.presence);
          if (cloud.live) {
            const frame = liveFrame(cloud.live);
            if (frame) (batch.live ??= []).push(frame);
          }
          if (cloud.run) {
            const changed = run(cloud.run.run);
            // A Cloud brain's run has no update time; this event is its newest change.
            if (!changed.updatedAt) changed.updatedAt = Date.now();
            (batch.runs ??= []).push({ run: changed, steps: cloud.run.steps.map(runStep) });
          }
        });
      } else if (!fromLocal && event.event !== "overflow") {
        // The build daemon's own local conversations are not shown while another owner serves them.
      } else if (event.event === "conversation-changed") {
        const change = (event.change ?? {}) as Json;
        if ((change.kind === "message" || change.kind === "message-updated") && change.message) {
          deliver((batch) => {
            (batch.messages ??= []).push(message(change.message as Json));
            // The summary (last seq, unread, preview) changed too: reread the inbox.
            batch.inboxStale = true;
          });
        } else if (change.kind === "conversation" && change.conversation) {
          deliver((batch) => {
            (batch.conversations ??= []).push(this.localRow(change.conversation as Json));
            // Its row (kind, name) is the owner's: read the rows again.
            if (this.homeRows.size > 0) batch.inboxStale = true;
          });
        } else {
          deliver((batch) => (batch.inboxStale = true));
        }
      } else if (event.event === "conversation-scheduled-changed") {
        // My Send Later queue changed (daemon sends only mine): reread it.
        deliver((batch) => (batch.scheduled ??= []).push(String(event.conversation)));
      } else if (event.event === "conversation-inbox-changed") {
        // My own pin or mark (the daemon sends only mine).
        deliver((batch) => {
          const change: HomeInboxChange = {
            conversation: String(event.conversation),
            pinned: event.pinned === true,
            markedUnread: event.marked_unread === true,
          };
          if (change.pinned && typeof event.pin_position === "number") change.pinPosition = event.pin_position;
          // This page's own pin/mark keeps the cheap path; any other means a row left my list (deleted Chief) or
          // another view changed: reread the rows.
          const own = this.ownInboxOps.get(change.conversation) ?? 0;
          if (own > 1) this.ownInboxOps.set(change.conversation, own - 1);
          else this.ownInboxOps.delete(change.conversation);
          this.listState.set(change.conversation, {
            pinned: change.pinned,
            pin_position: change.pinPosition,
            marked_unread: change.markedUnread,
          });
          (batch.inbox ??= []).push(change);
          if (own === 0 && this.homeRows.size > 0) batch.inboxStale = true;
        });
      } else if (event.event === "conversation-presence") {
        deliver((batch) =>
          (batch.presence ??= []).push({
            conversation: String(event.conversation),
            participants: (() => {
              if (!Array.isArray(event.participants)) return [];
              const rawList = event.participants as Json[];
              const out: { participant: string; viewing: boolean }[] = [];
              for (let i = 0; i < rawList.length; i += 1) {
                const p = rawList[i];
                if (p && typeof p.participant === "string") {
                  out.push({ participant: p.participant, viewing: p.viewing === true });
                }
              }
              return out;
            })(),
          }),
        );
      } else if (event.event === "conversation-typing") {
        deliver((batch) => {
          (batch.typing ??= []).push({
            conversation: String(event.conversation),
            participant: String(event.participant),
            on: event.on === true,
          });
          // The Chief stopped typing: its "working" on the owner's row may end.
          const owned = this.homeRows.get(String(event.conversation));
          if (event.on !== true && owned?.chief === event.participant && owned?.chief_state === "working")
            batch.inboxStale = true;
        });
      } else if (event.event === "conversation-draft") {
        const item = (event.item ?? {}) as Json;
        deliver((batch) =>
          (batch.drafts ??= []).push({
            conversation: String(event.conversation),
            participant: String(event.participant),
            turn: String(item.turn ?? ""),
            segment: num(item.segment),
            seq: num(item.seq),
            talk: item.kind !== "thought",
            text: String(item.text ?? ""),
            fresh: item.fresh === true,
            done: item.done === true,
          }),
        );
      } else if (event.event === "participant-avatar-changed" && typeof event.participant === "string") {
        const participant = event.participant;
        deliver((batch) => (batch.avatars ??= []).push(participant));
      } else if (event.event === "conversation-run-changed" && event.run) {
        deliver((batch) => {
          (batch.runs ??= []).push({
            run: run(event.run as Json),
            steps: ((event.steps as Json[] | undefined) ?? []).map(runStep),
          });
          // An ended run may end its Chief's "working" on the owner's row (a starting run shows at once via the
          // page's own runs).
          if (this.homeRows.size > 0 && (event.run as Json).status !== "running") batch.inboxStale = true;
        });
      } else if (event.event === "conversation-live" && event.frame && typeof event.frame === "object") {
        const frame = liveFrame(event.frame as Json);
        if (frame) deliver((batch) => (batch.live ??= []).push(frame));
      } else if (event.event === "overflow") {
        // The daemon ended the stream ("resubscribe to continue"): restart it and refetch what lost events
        // changed (inbox, open windows).
        this.streamStarted.delete(socket);
        // The events of this page's own pins and marks may be lost: the inbox is read again anyway.
        this.ownInboxOps.clear();
        // Lost cloud events too: the cloud inbox is listed again with the inbox.
        if (fromCloud) this.cloud.reset();
        void this.startSocketStream(socket).catch(() => deliver((batch) => (batch.connection = "offline")));
        deliver((batch) => {
          batch.inboxStale = true;
          batch.stale = [...this.opened];
          batch.presenceLost = true;
        });
      }
    };
    const offEvents = this.sockets.map((socket) => socket.onEvent(onSocketEvent(socket)));
    const offEvent = () => offEvents.forEach((off) => off());
    const offCloses = this.sockets.map((socket) =>
      socket.onClose(() => deliver((batch) => (batch.connection = "offline"))),
    );
    const offClose = () => offCloses.forEach((off) => off());
    try {
      await this.startStream();
    } catch (error) {
      offEvent();
      offClose();
      offCloud();
      throw error;
    }
    deliver((batch) => {
      batch.connection = "online";
      batch.inboxStale = true;
    });
    return () => {
      offEvent();
      offClose();
      offCloud();
    };
  }

  handle(_op: string, _handler: PageHandler): () => void {
    // The daemon calls no page op.
    return () => {};
  }
}
