// Pure derivations of the channels Home: the rail sections, the timeline rows (day lines, author
// heads, thread summaries) and a thread's replies. Everything here is a view over the owner's
// messages; nothing is stored. Threads come from the owner's thread root, else from the inline
// reply target. A root's count comes from the owner's stats (HomeThreadStats, every reply that is
// not retracted) plus the loaded replies the stats did not count yet; without stats, from the
// loaded window. A retracted reply never counts (it shows as deleted in the thread).
import type { HomeDraft } from "./drafts";
import type {
  HomeAttachment,
  HomeConversation,
  HomeLocation,
  HomeMessage,
  HomePart,
  HomeQuestion,
  HomeThreadObject,
  HomeThreadStats,
  HomeThreadStatus,
} from "./types";
import { sliceWhole } from "../../ui/wholeChars";

/** Messages closer than this from the same author share one head. */
const GROUP_GAP_MS = 5 * 60 * 1000;
const EMPTY_STRING_SET: ReadonlySet<string> = new Set();
const EMPTY_THREAD_STATS: ReadonlyMap<string, HomeThreadStats> = new Map();
const THREAD_LEAD_MD_RE = /^#+\s+|^[-*>]\s+|^\d+\.\s+/;
const THREAD_INLINE_MD_RE = /(\*\*|__|~~|\*|_|`)(\S(?:.*?\S)?)\1/g;
const THREAD_TRAIL_PUNCT_RE = /[:;,]\s*$/;

/** The channels: every group, and every titled room that repeats a member's direct message. With
 * one other member, the oldest conversation (created, then id; the rule HomeChiefName.select uses
 * for the Chief) is the direct message, whatever its title (the Chief's DM is titled "Chief" in
 * the user's language, and a user may rename it); a later titled one is a room made with
 * "Add channel". */
export function channelIds(conversations: Iterable<HomeConversation>, me?: string): Set<string> {
  const channels = new Set<string>();
  const byMember = new Map<string, HomeConversation[]>();
  for (const c of conversations) {
    if (c.kind === "group") {
      channels.add(c.id);
      continue;
    }
    let otherId: string | undefined;
    let otherCount = 0;
    const participants = c.participants;
    for (let i = 0; i < participants.length; i += 1) {
      const p = participants[i]!;
      if (p.id !== me) {
        otherId = p.id;
        otherCount += 1;
        if (otherCount > 1) break;
      }
    }
    if (otherCount !== 1 || otherId === undefined) {
      channels.add(c.id);
    } else {
      const list = byMember.get(otherId);
      if (list) list.push(c);
      else byMember.set(otherId, [c]);
    }
  }
  for (const list of byMember.values()) {
    if (list.length <= 1) continue;
    let oldestIdx = 0;
    let oldestAt = list[0]!.createdAt ?? list[0]!.updatedAt;
    let oldestId = list[0]!.id;
    for (let i = 1; i < list.length; i += 1) {
      const c = list[i]!;
      const at = c.createdAt ?? c.updatedAt;
      if (at < oldestAt || (at === oldestAt && c.id < oldestId)) {
        oldestIdx = i;
        oldestAt = at;
        oldestId = c.id;
      }
    }
    for (let i = 0; i < list.length; i += 1) {
      if (i === oldestIdx) continue;
      const c = list[i]!;
      if (c.title) channels.add(c.id);
    }
  }
  return channels;
}

/** The conversations with each Chief's current name (its record) on its direct messages: the
 * title and the participant's name. A channel keeps its own title; the same map comes back when
 * nothing changes. */
export function withChiefNames(
  conversations: ReadonlyMap<string, HomeConversation>,
  channels: ReadonlySet<string>,
  me: string | undefined,
  chiefs: ReadonlyMap<string, { name: string }>,
  cache?: RenamedCache,
): ReadonlyMap<string, HomeConversation> {
  if (chiefs.size === 0) {
    cache?.clear();
    return conversations;
  }
  let changed: Map<string, HomeConversation> | undefined;
  let seen: Set<string> | undefined;
  for (const c of conversations.values()) {
    if (channels.has(c.id)) continue;
    let other: HomeConversation["participants"][number] | undefined;
    let otherCount = 0;
    const participants = c.participants;
    for (let i = 0; i < participants.length; i += 1) {
      const p = participants[i]!;
      if (p.id !== me) {
        other = p;
        otherCount += 1;
        if (otherCount > 1) break;
      }
    }
    const record = otherCount === 1 && other?.chief ? chiefs.get(other.id) : undefined;
    if (!record || (c.title === record.name && other!.name === record.name)) continue;
    changed ??= new Map(conversations);
    if (cache) {
      seen ??= new Set<string>();
      seen.add(c.id);
    }
    // The same conversation under the same name is the object the list already holds: its memo row
    // draws again only when the conversation or the Chief's name changed.
    const held = cache?.get(c.id);
    if (held && held.input === c && held.name === record.name) {
      changed.set(c.id, held.output);
      continue;
    }
    const otherId = other!.id;
    const output = {
      ...c,
      title: record.name,
      participants: participants.map((p) => (p.id === otherId ? { ...p, name: record.name } : p)),
    };
    cache?.set(c.id, { input: c, name: record.name, output });
    changed.set(c.id, output);
  }
  if (cache && cache.size > 0) {
    if (!seen) cache.clear();
    else for (const id of cache.keys()) if (!seen.has(id)) cache.delete(id);
  }
  return changed ?? conversations;
}

/** withChiefNames' renamed conversations by id: the input it renamed, the name, and the result. */
export type RenamedCache = Map<string, { input: HomeConversation; name: string; output: HomeConversation }>;

/** withChiefNames over its own RenamedCache: each call keeps the renamed conversations of the last
 * one while their input and name hold. One per page, so the cache lives with it and not in a ref. */
export function chiefNamer(): (
  conversations: ReadonlyMap<string, HomeConversation>,
  channels: ReadonlySet<string>,
  me: string | undefined,
  chiefs: ReadonlyMap<string, { name: string }>,
) => ReadonlyMap<string, HomeConversation> {
  const cache: RenamedCache = new Map();
  return (conversations, channels, me, chiefs) => withChiefNames(conversations, channels, me, chiefs, cache);
}

/**
 * A reply's conversations, each one that did not change kept as the object the page already holds:
 * the inbox re-sends the whole list, and a memoized row draws again only for the one that changed.
 */
export function keepUnchanged(
  previous: ReadonlyMap<string, HomeConversation>,
  next: readonly HomeConversation[],
): HomeConversation[] {
  if (previous.size === 0) return [...next];
  const out: HomeConversation[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const conversation = next[i]!;
    const old = previous.get(conversation.id);
    out.push(old && sameValue(old, conversation) ? old : conversation);
  }
  return out;
}

/** Equal as data: the same primitives, arrays and plain objects (a conversation's participants). */
function sameValue(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  const aIsArr = Array.isArray(a);
  if (aIsArr !== Array.isArray(b)) return false;
  if (aIsArr) {
    const arrA = a as readonly unknown[];
    const arrB = b as readonly unknown[];
    if (arrA.length !== arrB.length) return false;
    for (let i = 0; i < arrA.length; i += 1) {
      if (i in arrA !== i in arrB || !sameValue(arrA[i], arrB[i])) return false;
    }
    return true;
  }
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.prototype.hasOwnProperty.call(objA, key)) continue;
    aCount += 1;
    if (!Object.prototype.hasOwnProperty.call(objB, key) || !sameValue(objA[key], objB[key])) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (Object.prototype.hasOwnProperty.call(objB, key)) bCount += 1;
  }
  return aCount === bCount;
}

/** The rail and header name: the title, else the other participants' names. */
export function conversationName(conversation: HomeConversation, me: string | undefined): string {
  if (conversation.title) return conversation.title;
  const participants = conversation.participants;
  let out = "";
  for (let i = 0; i < participants.length; i += 1) {
    const p = participants[i]!;
    if (p.id === me || !p.name) continue;
    out = out ? `${out}, ${p.name}` : p.name;
  }
  return out;
}

/** A thread's status from its root's object and the newest live reply's seq (the owner's rule):
 * resolved only while no reply came after the resolution. */
export function threadStatus(thread: HomeThreadObject | undefined, lastReplySeq: number | undefined): HomeThreadStatus {
  const resolved = thread?.resolved;
  return resolved && (lastReplySeq === undefined || lastReplySeq <= resolved.seq) ? "resolved" : "open";
}

/** The longest derived title (the row truncates by width before this). */
const TITLE_MAX = 120;

/** A thread's title: its own, else the root's first non-empty line without Markdown marks or a
 * trailing colon. */
export function threadTitle(root: HomeMessage): string {
  if (root.thread?.title) return root.thread.title;
  const body = messageText(root);
  let line = "";
  let start = 0;
  const len = body.length;
  while (start <= len) {
    const nl = body.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const candidate = (start === 0 && nl < 0 ? body : body.slice(start, end)).trim();
    if (candidate.length > 0) {
      line = candidate;
      break;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  const plain = line
    .replace(THREAD_LEAD_MD_RE, "")
    // Paired emphasis and code marks only: `fix_sidebar_bug` and `~/path` keep their characters.
    .replace(THREAD_INLINE_MD_RE, "$2")
    .replace(THREAD_TRAIL_PUNCT_RE, "");
  return plain.length > TITLE_MAX ? `${sliceWhole(plain, TITLE_MAX - 1)}…` : plain;
}

/** The thread a message belongs to (its root's id), or undefined for a top-level message. A reply
 * without the owner's root (from before threads, or an inline reply) is in the thread of the message it
 * answers; `withThreadRoots` gives it that message's root when the answered message is a thread reply. */
export function threadOf(message: HomeMessage): string | undefined {
  const root = message.threadRoot ?? message.replyTo?.message;
  return root && root !== message.id ? root : undefined;
}

/** What a person reads for a work part (Swift `WorkRef.shownText`): its preview, else its title when
 * that is a name of its own. Undefined when it has neither: the session id is a machine name, never
 * shown (a Chief turn that ends without a reply posts such a part as its done marker). */
export function workShownText(part: Extract<HomePart, { type: "work" }>): string | undefined {
  const preview = part.preview?.trim();
  if (preview) return preview;
  const title = part.title.trim();
  return !title || title === (part.session ?? part.title) ? undefined : title;
}

/** A question as plain text (Swift `AgentQuestion.transcriptText`): each prompt with its numbered
 * options, or with the chosen answers once answered. */
export function questionText(question: HomeQuestion): string {
  const items = question.items;
  if (items.length === 0) return "";
  let out = "";
  const answered = question.state.kind === "answered";
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    let block: string;
    if (answered && question.state.kind === "answered") {
      const chosen = question.state.selections[item.id];
      const ids = chosen?.optionIds;
      let optMap: Map<string, string> | undefined;
      if (ids && ids.length > 2 && item.options.length > 4) {
        optMap = new Map();
        for (let k = 0; k < item.options.length; k += 1) {
          const option = item.options[k]!;
          if (!optMap.has(option.id)) optMap.set(option.id, option.label);
        }
      }
      let labels = "";
      let labelCount = 0;
      if (ids) {
        for (let j = 0; j < ids.length; j += 1) {
          const id = ids[j]!;
          let label: string | undefined;
          if (optMap) {
            label = optMap.get(id);
          } else {
            for (let k = 0; k < item.options.length; k += 1) {
              const opt = item.options[k]!;
              if (opt.id === id) {
                label = opt.label;
                break;
              }
            }
          }
          const resolved = label ?? id;
          labels = labelCount === 0 ? resolved : `${labels}, ${resolved}`;
          labelCount += 1;
        }
      }
      if (chosen?.other) labels = labelCount === 0 ? chosen.other : `${labels}, ${chosen.other}`;
      block = `${item.prompt}\n✓ ${labels}`;
    } else {
      block = item.prompt;
      for (let j = 0; j < item.options.length; j += 1) {
        block += `\n${j + 1}. ${item.options[j]!.label}`;
      }
    }
    out = i === 0 ? block : `${out}\n\n${block}`;
  }
  return out;
}

/** A place's coordinates as the native copy writes them (`lat, lon`). */
export const coordinates = (place: HomeLocation): string => `${place.latitude}, ${place.longitude}`;

/** A part's plain text (Swift `MessagePart.plainText`): list previews, search, copy. */
export function partText(part: HomePart): string {
  switch (part.type) {
    case "text":
    case "other":
      return part.text;
    case "work":
      return workShownText(part) ?? "";
    case "attachment":
      return part.name;
    case "question":
      return questionText(part);
    case "link_preview":
      return part.title ?? part.url;
    case "location":
      return part.label ?? coordinates(part);
    case "widget":
      return part.fallback;
  }
}

export function messageText(message: HomeMessage): string {
  const parts = message.parts;
  const len = parts.length;
  if (len === 0) return "";
  if (len === 1) return partText(parts[0]!);
  let out = partText(parts[0]!);
  for (let i = 1; i < len; i += 1) {
    out += `\n${partText(parts[i]!)}`;
  }
  return out;
}

export function mentionsMe(message: HomeMessage, me: string | undefined): boolean {
  if (!me) return false;
  const parts = message.parts;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (part.type !== "text") continue;
    const mentions = part.mentions;
    for (let j = 0; j < mentions.length; j += 1) {
      if (mentions[j]!.participant === me) return true;
    }
  }
  return false;
}

export interface ThreadSummary {
  count: number;
  lastAt: number;
  authors: string[];
  /** Replies after my read cursor when the conversation opened. */
  unread: number;
}

export type TimelineRow =
  | { kind: "day"; key: string; at: number }
  | { kind: "new"; key: string }
  | {
      kind: "message";
      key: string;
      message: HomeMessage;
      head: boolean;
      thread?: ThreadSummary;
      /** Indent level in the thread panel (0 = none). */
      depth?: number;
      /** The reply this one answers, shown above it when the indent is capped. */
      parent?: HomeMessage;
    }
  | { kind: "draft"; key: string; draft: HomeDraft; head: boolean }
  | { kind: "replies"; key: string; count: number };

const DAY_MS = 86_400_000;

function createDayKeyResolver() {
  let dayStart = Number.NaN;
  let dayEnd = Number.NaN;
  let cached = "";
  return (at: number): string => {
    if (at >= dayStart && at < dayEnd) return cached;
    const date = new Date(at);
    const year = date.getFullYear();
    const month = date.getMonth();
    const dom = date.getDate();
    const key = `${year}-${month}-${dom}`;
    if (year >= 100 && Number.isFinite(year)) {
      const startDate = new Date(year, month, dom);
      const endDate = new Date(year, month, dom + 1);
      const startMs = startDate.getTime();
      const endMs = endDate.getTime();
      if (startDate.getTimezoneOffset() === endDate.getTimezoneOffset() && endMs - startMs === DAY_MS) {
        dayStart = startMs;
        dayEnd = endMs;
        cached = key;
      } else {
        dayStart = Number.NaN;
        dayEnd = Number.NaN;
      }
    } else {
      dayStart = Number.NaN;
      dayEnd = Number.NaN;
    }
    return key;
  };
}

/** What showed as new when the conversation opened (HomeSnapshot.unseen). */
export interface Unseen {
  after: number;
  through: number;
}

const isUnseen = (message: HomeMessage, unseen: Unseen | undefined, me: string | undefined) =>
  unseen !== undefined && message.seq > unseen.after && message.seq <= unseen.through && message.author !== me;

/** Thread summaries by root id (one pass over the loaded window). With the owner's stats of a
 * root, the count is the owner's plus the loaded replies after its last counted seq, so a reply
 * is never counted twice and replies outside the window still count. */
export function threadSummaries(
  messages: readonly HomeMessage[],
  unseen?: Unseen,
  me?: string,
  seen: ReadonlySet<string> = EMPTY_STRING_SET,
  owner: ReadonlyMap<string, HomeThreadStats> = EMPTY_THREAD_STATS,
): Map<string, ThreadSummary> {
  const summaries = new Map<string, ThreadSummary>();
  const hasOwner = owner.size > 0;
  if (hasOwner) {
    for (const [root, stats] of owner) {
      if (stats.replyCount > 0)
        summaries.set(root, {
          count: stats.replyCount,
          lastAt: stats.lastReplyAt ?? 0,
          authors: [...stats.authors],
          unread: 0,
        });
    }
  }
  for (let i = 0; i < messages.length; i += 1) {
    const message = messages[i]!;
    const root = threadOf(message);
    if (!root || message.retracted) continue;
    const stats = hasOwner ? owner.get(root) : undefined;
    const counted = stats !== undefined && message.seq <= (stats.lastReplySeq ?? 0);
    let summary = summaries.get(root);
    if (summary === undefined) {
      summary = { count: 0, lastAt: 0, authors: [], unread: 0 };
      summaries.set(root, summary);
    }
    if (!counted) summary.count += 1;
    if (unseen !== undefined && !seen.has(root) && isUnseen(message, unseen, me)) summary.unread += 1;
    if (message.createdAt > summary.lastAt) summary.lastAt = message.createdAt;
    if (!summary.authors.includes(message.author)) summary.authors.push(message.author);
  }
  return summaries;
}

/** A thread's reply count: the owner's stats plus the loaded replies after them, else the loaded
 * replies; retracted replies never count. */
export function replyCount(replies: readonly HomeMessage[], stats: HomeThreadStats | undefined): number {
  if (!stats) {
    let count = 0;
    for (let i = 0; i < replies.length; i += 1) {
      if (!replies[i]!.retracted) count += 1;
    }
    return count;
  }
  const after = stats.lastReplySeq ?? 0;
  let extra = 0;
  for (let i = 0; i < replies.length; i += 1) {
    const reply = replies[i]!;
    if (!reply.retracted && reply.seq > after) extra += 1;
  }
  return stats.replyCount + extra;
}

/** Top-level messages with day lines, author heads and a "New" line before the first message that
 * was unread when the conversation opened (not my own); thread replies stay in the thread panel. */
export function timelineRows(
  messages: readonly HomeMessage[],
  unseen?: Unseen,
  me?: string,
  seenThreads?: ReadonlySet<string>,
  owner?: ReadonlyMap<string, HomeThreadStats>,
): TimelineRow[] {
  const summaries = threadSummaries(messages, unseen, me, seenThreads, owner);
  const rows: TimelineRow[] = [];
  const resolveDay = createDayKeyResolver();
  let previous: HomeMessage | undefined;
  let prevDay: string | undefined;
  let marked = false;
  for (let i = 0; i < messages.length; i += 1) {
    const message = messages[i]!;
    if (threadOf(message)) continue;
    const day = resolveDay(message.createdAt);
    const newDay = previous === undefined || prevDay !== day;
    if (newDay) rows.push({ kind: "day", key: `day-${day}`, at: message.createdAt });
    const fresh = !marked && isUnseen(message, unseen, me);
    if (fresh) {
      marked = true;
      rows.push({ kind: "new", key: "new-line" });
    }
    const head =
      fresh ||
      newDay ||
      previous!.author !== message.author ||
      message.createdAt - previous!.createdAt > GROUP_GAP_MS ||
      summaries.has(previous!.id);
    rows.push({ kind: "message", key: message.id, message, head, thread: summaries.get(message.id) });
    previous = message;
    prevDay = day;
  }
  return rows;
}

/** A thread's root (when loaded) and its replies in order. */
export function threadMessages(
  messages: readonly HomeMessage[],
  root: string,
): { root?: HomeMessage; replies: HomeMessage[] } {
  let rootMessage: HomeMessage | undefined;
  const replies: HomeMessage[] = [];
  for (let i = 0; i < messages.length; i += 1) {
    const message = messages[i]!;
    if (rootMessage === undefined && message.id === root) rootMessage = message;
    if (threadOf(message) === root) replies.push(message);
  }
  return { root: rootMessage, replies };
}

/** Most indent levels the thread panel draws; a deeper reply keeps this indent and names its parent. */
export const MAX_THREAD_INDENT = 4;

/** One reply in the thread tree: its depth (1 = a reply to the root) and its parent when that is
 * another reply. */
export interface ThreadNode {
  message: HomeMessage;
  depth: number;
  parent?: HomeMessage;
}

/** The thread's replies in tree order (each reply after its parent, siblings by seq). The parent is
 * `replyTo` (threads nest without a limit, conversation-tree-v1); a reply whose parent is the root,
 * is not loaded, or is outside the thread is a first-level reply. */
export function threadTree(replies: readonly HomeMessage[], root: string): ThreadNode[] {
  if (replies.length === 0) return [];
  const byId = new Map<string, HomeMessage>();
  for (let i = 0; i < replies.length; i += 1) {
    const message = replies[i]!;
    byId.set(message.id, message);
  }
  const children = new Map<string, HomeMessage[]>();
  for (let i = 0; i < replies.length; i += 1) {
    const message = replies[i]!;
    const parent = message.replyTo?.message;
    const key = parent && parent !== root && parent !== message.id && byId.has(parent) ? parent : root;
    const list = children.get(key);
    if (list) list.push(message);
    else children.set(key, [message]);
  }
  const nodes: ThreadNode[] = [];
  const seen = new Set<string>();
  const walk = (id: string, depth: number) => {
    const list = children.get(id);
    if (!list) return;
    if (list.length > 1) {
      let sorted = true;
      for (let i = 1; i < list.length; i += 1) {
        if (list[i]!.seq < list[i - 1]!.seq) {
          sorted = false;
          break;
        }
      }
      if (!sorted) list.sort((a, b) => a.seq - b.seq);
    }
    const parent = id === root ? undefined : byId.get(id);
    for (let i = 0; i < list.length; i += 1) {
      const message = list[i]!;
      if (seen.has(message.id)) continue;
      seen.add(message.id);
      nodes.push(parent ? { message, depth, parent } : { message, depth });
      walk(message.id, depth + 1);
    }
  };
  walk(root, 1);
  return nodes;
}

/** The link of a conversation or one of its messages (cmux-conversation `format_link`): the same
 * text in every UI, opened by the daemon's `conversation-link-resolve`. */
export function messageLink(conversation: string, message?: string, scheme = "cmux"): string {
  return message
    ? `${scheme}://conversation/${conversation}/message/${message}`
    : `${scheme}://conversation/${conversation}`;
}

/** The conversation and message a cmux link names (`cmux[-<tag>]://conversation/<id>[/message/<id>]`;
 * query and fragment ignored), the daemon's link grammar. Ids may also hold `-` (the page only opens
 * a conversation it already lists this way). */
const CONVERSATION_LINK_RE = /^cmux(?:-[a-z0-9]+)*:\/\/conversation\/([\w-]+)(?:\/message\/([\w-]+))?\/?(?:[?#].*)?$/i;
const HASH_LINK_RE = /^#\/(conversation\/[A-Za-z0-9_]+(?:\/message\/[A-Za-z0-9_]+)?)\/?$/;

export function parseConversationLink(url: string): { conversation: string; message?: string } | undefined {
  if (url.length > 512) return undefined;
  const match = CONVERSATION_LINK_RE.exec(url);
  if (!match) return undefined;
  return match[2] ? { conversation: match[1]!, message: match[2] } : { conversation: match[1]! };
}

/** The link a page URL's hash carries (`#/conversation/<id>[/message/<id>]`), as a cmux link. */
export function hashLink(hash: string): string | undefined {
  const match = HASH_LINK_RE.exec(hash);
  return match ? `cmux://${match[1]}` : undefined;
}

/** Merges a page or event messages into an ascending window by seq; a newer copy replaces the old one.
 * Replies without a root get their thread's root (`withThreadRoots`). */
function isStrictlyAscendingSeq(messages: readonly HomeMessage[]): boolean {
  if (messages.length === 0) return true;
  let prev = messages[0]!.seq;
  if (!Number.isFinite(prev)) return false;
  for (let i = 1; i < messages.length; i += 1) {
    const seq = messages[i]!.seq;
    if (!(seq > prev) || !Number.isFinite(seq)) return false;
    prev = seq;
  }
  return true;
}

export function mergeMessages(
  window: readonly HomeMessage[],
  incoming: readonly HomeMessage[],
  limit: number,
): HomeMessage[] {
  if (incoming.length === 0) return window as HomeMessage[];
  let sorted: HomeMessage[];
  if (isStrictlyAscendingSeq(window) && isStrictlyAscendingSeq(incoming)) {
    if (window.length === 0 || incoming[0]!.seq > window[window.length - 1]!.seq) {
      sorted = [...window, ...incoming];
    } else if (incoming.length === 1) {
      const msg = incoming[0]!;
      let lo = 0;
      let hi = window.length;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (window[mid]!.seq < msg.seq) lo = mid + 1;
        else hi = mid;
      }
      if (lo < window.length && window[lo]!.seq === msg.seq) {
        sorted = [...window];
        sorted[lo] = msg;
      } else {
        sorted = [...window.slice(0, lo), msg, ...window.slice(lo)];
      }
    } else {
      // Two-pointer O(W + I) merge of two strictly ascending arrays (incoming overwrites equal seq).
      const mergedSeq: HomeMessage[] = [];
      let wi = 0;
      let ii = 0;
      const wLen = window.length;
      const iLen = incoming.length;
      while (wi < wLen && ii < iLen) {
        const w = window[wi]!;
        const inc = incoming[ii]!;
        if (w.seq < inc.seq) {
          mergedSeq.push(w);
          wi += 1;
        } else if (inc.seq < w.seq) {
          mergedSeq.push(inc);
          ii += 1;
        } else {
          mergedSeq.push(inc);
          wi += 1;
          ii += 1;
        }
      }
      while (wi < wLen) {
        mergedSeq.push(window[wi]!);
        wi += 1;
      }
      while (ii < iLen) {
        mergedSeq.push(incoming[ii]!);
        ii += 1;
      }
      sorted = mergedSeq;
    }
  } else {
    const bySeq = new Map<number, HomeMessage>();
    for (const message of window) bySeq.set(message.seq, message);
    for (const message of incoming) bySeq.set(message.seq, message);
    sorted = [...bySeq.values()].sort((a, b) => a.seq - b.seq);
  }
  const merged = withThreadRoots(sorted);
  return merged.length > limit ? merged.slice(merged.length - limit) : merged;
}

/** The messages with each reply that has no root of its own (`replyTo` only) given the root of the
 * loaded thread reply it answers, through any chain of such replies. A reply to a thread reply then
 * shows in that thread, not under the reply as a thread of its own (a top-level row with the reply
 * drawn again above it); one that answers a top-level message keeps `threadOf`'s rule. */
export function withThreadRoots(messages: HomeMessage[]): HomeMessage[] {
  let hasReplyWithoutRoot = false;
  for (let i = 0; i < messages.length; i += 1) {
    const message = messages[i]!;
    if (!message.threadRoot && message.replyTo) {
      hasReplyWithoutRoot = true;
      break;
    }
  }
  if (!hasReplyWithoutRoot) return messages;
  const byId = new Map<string, HomeMessage>();
  for (let i = 0; i < messages.length; i += 1) {
    const message = messages[i]!;
    byId.set(message.id, message);
  }
  // Each message's resolved thread, once per call (a long chain of replies is walked once).
  const known = new Map<string, string | undefined>();
  // The thread `message` is in: its root, else the thread of the message it answers, else that
  // message (top level); undefined at the top level, in a reply loop, or when the chain leaves the
  // loaded messages.
  const rootOf = (message: HomeMessage, seen: Set<string>): string | undefined => {
    if (message.threadRoot) return message.threadRoot;
    if (known.has(message.id)) return known.get(message.id);
    const target = message.replyTo?.message;
    if (!target || target === message.id || seen.has(target)) return undefined;
    seen.add(message.id);
    // A chain that leaves the loaded messages is unknown: nothing is saved until the older page
    // brings it in, so a derived root never sticks to a reply (it would read as the owner's later).
    const answered = byId.get(target);
    const root = answered ? (rootOf(answered, seen) ?? (answered.replyTo ? undefined : target)) : undefined;
    known.set(message.id, root);
    return root;
  };
  let resolved: HomeMessage[] | undefined;
  const seen = new Set<string>();
  for (let index = 0; index < messages.length; index += 1) {
    const message = messages[index]!;
    if (message.threadRoot || !message.replyTo) continue;
    seen.clear();
    const root = rootOf(message, seen);
    // The answered message itself is what `threadOf` reads already: the message stays as it is.
    if (!root || root === message.id || root === message.replyTo.message) continue;
    resolved ??= messages.slice();
    resolved[index] = { ...message, threadRoot: root };
  }
  return resolved ?? messages;
}

/** The timeline with the running reply as its last row (grouped under the author's own last
 * message). The row's key is the turn, so the row keeps its place while it grows. */
export function withDraft(rows: TimelineRow[], draft: HomeDraft | undefined): TimelineRow[] {
  if (!draft) return rows;
  const last = rows.at(-1);
  const head = !(last?.kind === "message" && last.message.author === draft.participant && !last.thread);
  return [...rows, { kind: "draft", key: `draft-${draft.turn}`, draft, head }];
}

/** My newest top-level text message in the window that I can still edit (Up in the composer). */
export function lastEditable(
  messages: readonly HomeMessage[],
  me: string | undefined,
  /** Thread roots: the timeline shows them as thread rows, so they are edited in the sheet. */
  roots: ReadonlySet<string> = EMPTY_STRING_SET,
): HomeMessage | undefined {
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    const message = messages[index]!;
    if (message.author !== me || message.retracted || threadOf(message) || roots.has(message.id)) continue;
    const parts = message.parts;
    if (parts.length > 0) {
      let allText = true;
      for (let j = 0; j < parts.length; j += 1) {
        if (parts[j]!.type !== "text") {
          allText = false;
          break;
        }
      }
      if (allText) return message;
    }
  }
  return undefined;
}

/** The other participants (an @ mention's choices). */
export function others(conversation: HomeConversation | undefined, me: string | undefined) {
  return conversation ? conversation.participants.filter((p) => p.id !== me) : [];
}

/** The id prefix of a message I sent that the owner has not shown yet. */
export const PENDING_PREFIX = "pending:";

/** My pending sends of one conversation as messages after the window (seq after `afterSeq`), so
 * the timeline and the thread tree place them like owner messages. */
export function pendingMessages(
  pending: readonly {
    key: string;
    conversation: string;
    text: string;
    attachments?: readonly HomeAttachment[];
    threadRoot?: string;
    replyTo?: string;
    createdAt: number;
  }[],
  conversation: string | undefined,
  me: string | undefined,
  afterSeq: number,
): HomeMessage[] {
  if (!conversation || !me || pending.length === 0) return [];
  const out: HomeMessage[] = [];
  for (let i = 0; i < pending.length; i += 1) {
    const entry = pending[i]!;
    if (entry.conversation !== conversation) continue;
    const parts: HomePart[] = [];
    if (entry.text) parts.push({ type: "text", text: entry.text, mentions: [] });
    if (entry.attachments) {
      for (let j = 0; j < entry.attachments.length; j += 1) parts.push(entry.attachments[j]!);
    }
    const message: HomeMessage = {
      id: `${PENDING_PREFIX}${entry.key}`,
      conversation,
      seq: afterSeq + 1 + out.length,
      author: me,
      createdAt: entry.createdAt,
      retracted: false,
      parts,
      reactions: [],
      clientMessageId: entry.key,
    };
    if (entry.threadRoot) message.threadRoot = entry.threadRoot;
    if (entry.replyTo) message.replyTo = { message: entry.replyTo, partIndex: 0 };
    out.push(message);
  }
  return out;
}

function compareChronological(a: HomeConversation, b: HomeConversation): number {
  return activityAt(b) - activityAt(a) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0);
}

function comparePinned(a: HomeConversation, b: HomeConversation): number {
  return (a.pinPosition ?? 0) - (b.pinPosition ?? 0) || compareChronological(a, b);
}

/** Every conversation, newest activity first (the one chronological list: rooms and people). */
export function chronological(conversations: Iterable<HomeConversation>): HomeConversation[] {
  return [...conversations].sort(compareChronological);
}

/** The list as it shows: my pinned conversations first, in my pin order (lower position first),
 * then every other conversation newest activity first. */
export function listOrder(conversations: Iterable<HomeConversation>): {
  pinned: HomeConversation[];
  rest: HomeConversation[];
} {
  const pinned: HomeConversation[] = [];
  const rest: HomeConversation[] = [];
  for (const conversation of conversations) {
    if (conversation.pinned) pinned.push(conversation);
    else rest.push(conversation);
  }
  if (pinned.length > 1) pinned.sort(comparePinned);
  if (rest.length > 1) rest.sort(compareChronological);
  return { pinned, rest };
}

/** Unread as the list shows it: messages after my read cursor, or my own unread mark. */
export function isUnread(conversation: HomeConversation): boolean {
  return (conversation.unread > 0 || conversation.markedUnread === true) && !conversation.muted;
}

/** A conversation's last activity: its last message, else its last change (a new, empty room). */
export function activityAt(conversation: HomeConversation): number {
  return conversation.lastAt ?? conversation.updatedAt;
}

/** A Chief's live state as its row and header show it. */
export type ChiefState = "working" | "waiting" | "idle";

/** The state of the Chief a direct message is with (undefined: not a Chief's direct message).
 * Working: it types or writes a reply now, or its last message carries running work. Waiting:
 * its last message carries work that waits for me. Else idle. */
export function chiefState(
  conversation: HomeConversation,
  me: string | undefined,
  active: ReadonlySet<string> | undefined,
): ChiefState | undefined {
  const participants = conversation.participants;
  let onlyOther: HomeConversation["participants"][number] | undefined;
  let otherCount = 0;
  for (let i = 0; i < participants.length; i += 1) {
    const p = participants[i]!;
    if (p.id !== me) {
      onlyOther = p;
      otherCount += 1;
      if (otherCount > 1) return undefined;
    }
  }
  const chief = otherCount === 1 && onlyOther?.chief ? onlyOther : undefined;
  if (!chief) return undefined;
  if (active?.has(chief.id)) return "working";
  // The owner's state when it derives one (home-inbox-v1): its typing and runs in every
  // conversation; the page re-reads the rows when a run ends or the Chief stops typing.
  if (conversation.chiefState) return conversation.chiefState;
  if (conversation.lastAuthor === chief.id && conversation.lastWork === "waiting") return "waiting";
  if (conversation.lastAuthor === chief.id && conversation.lastWork === "running") return "working";
  return "idle";
}
