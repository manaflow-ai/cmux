// The Messages transcript's rows, derived from the conversation's data (a port of MessagesLab's
// `RowBuilder.rows` and `receiptTargets`, Packages/Shared/CmuxMessagesLab/.../Vendor/catalyst/Layout.swift,
// with HomeMapping's delivery status). Pure: the same data and clock give the same rows, so the
// window can lay them out from estimates and a send moves only what is below the change.
//
// The rules, as the Swift transcript has them:
// - A time label (day bold, then the time) heads the first message and any message more than an
//   hour after the one above it (macOS 27's Messages).
// - A group is one sender's messages less than a minute apart, in one thread; the last bubble of a
//   group has the tail. In a group chat another person's run gets their name over its first bubble
//   and their avatar beside its last.
// - "Read" (with its time) goes under my newest message another participant has read; "Delivered"
//   under my newest committed message after it. A failed send says "Not Delivered".
// - Others typing show one typing bubble at the end; a participant whose reply is streaming shows
//   that reply as its bubble instead.
// - Gaps are Messages' measured ones (points, drawn as CSS pixels).
import { PENDING_PREFIX, pendingMessages, threadOf } from "../model";
import type { HomeDraft } from "../drafts";
import type { PendingSend } from "../store";
import type { HomeConversation, HomeMessage, HomeParticipant, HomePart, HomeReaction } from "../types";

/** Messages under a minute apart from one sender in one thread are one group (`RowBuilder.groupGap`). */
export const GROUP_GAP_MS = 60_000;
/** A time label heads a message more than an hour after the one above (`RowBuilder.separatorGap`, macOS 27). */
export const SEPARATOR_GAP_MS = 60 * 60_000;

/** Another participant's read cursor: the newest seq they read, and when. */
export interface ReadCursor {
  seq: number;
  at: number;
}

/** My message's delivery: sending (pending), failed (pending, the owner refused or never answered),
 * delivered (committed) or read (another participant's read cursor reached it). */
export type Delivery =
  | { state: "sending" }
  | { state: "failed" }
  | { state: "delivered" }
  | { state: "read"; at: number };

/** What the rows derive from (the view reads only these). */
export interface TranscriptData {
  me: string;
  conversation: HomeConversation;
  /** Confirmed messages, ascending by seq. */
  messages: readonly HomeMessage[];
  /** My sends the owner has not shown yet (the store's intent log), oldest first. */
  pending?: readonly PendingSend[];
  /** The other participants' read cursors, by participant id. */
  readCursors?: Readonly<Record<string, ReadCursor>>;
  /** Participant ids typing in the conversation. */
  typing?: readonly string[];
  /** A participant's running reply (`conversation-draft`), drawn as their bubble. */
  draft?: HomeDraft;
  /** Older messages exist before the first one: the top row loads them. */
  hasOlder?: boolean;
  loadingOlder?: boolean;
}

interface RowBase {
  key: string;
  /** Space above the row (CSS px), part of its measured height. */
  gap: number;
}

export type TranscriptRow =
  | (RowBase & { kind: "older"; loading: boolean })
  | (RowBase & { kind: "separator"; at: number })
  | (RowBase & { kind: "name"; participant: HomeParticipant })
  | (RowBase & {
      kind: "bubble";
      message: HomeMessage;
      /** One text-like part, or a run of attachment parts. */
      parts: readonly HomePart[];
      partIndex: number;
      outgoing: boolean;
      tail: boolean;
      /** A group chat's other person: their avatar beside this, the last bubble of their run. */
      avatar?: HomeParticipant;
      /** A group chat's other person: the bubble sits right of the avatar column. */
      indent: boolean;
      delivery?: Delivery;
      reactions: readonly HomeReaction[];
      /** The author is an agent: the text is Markdown (code, tables, diagrams). */
      markdown: boolean;
      /** A running reply, still growing. */
      streaming?: boolean;
    })
  | (RowBase & { kind: "label"; outgoing: boolean; label: "edited" | "notDelivered" })
  | (RowBase & { kind: "unsent"; outgoing: boolean })
  | (RowBase & { kind: "receipt"; receipt: "read" | "delivered"; at?: number })
  | (RowBase & { kind: "typing"; participants: readonly string[] });

/** The id prefix of a running reply's message. */
export const STREAM_PREFIX = "stream:";

const isTextLike = (part: HomePart) => part.type !== "attachment";

/** The other participants' read cursors, by id (HomeMapping reads the first reader by id). */
export function readersOf(readCursors: Readonly<Record<string, ReadCursor>> | undefined, me: string) {
  if (!readCursors) return [];
  const out: { id: string; seq: number; at: number }[] = [];
  for (const id in readCursors) {
    if (id === me || !Object.prototype.hasOwnProperty.call(readCursors, id)) continue;
    const cursor = readCursors[id]!;
    out.push({ id, seq: cursor.seq, at: cursor.at });
  }
  if (out.length > 1) out.sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
  return out;
}

/** My message's delivery (HomeMapping `status`): undefined for others' messages. */
export function deliveryOf(
  message: HomeMessage,
  me: string,
  failed: ReadonlySet<string>,
  readers: readonly { id: string; seq: number; at: number }[],
): Delivery | undefined {
  if (message.author !== me) return undefined;
  if (message.id.startsWith(PENDING_PREFIX))
    return failed.has(message.id.slice(PENDING_PREFIX.length)) ? { state: "failed" } : { state: "sending" };
  for (let i = 0; i < readers.length; i += 1) {
    const cursor = readers[i]!;
    if (cursor.seq >= message.seq) return { state: "read", at: cursor.at };
  }
  return { state: "delivered" };
}

/** Strictly-increasing `seq` envelope of id-ordered readers: a later reader with `seq <= prevMax`
 * can never be the first reader with `cursor.seq >= message.seq`. */
function readerEnvelope(readers: readonly { id: string; seq: number; at: number }[]): { seq: number; at: number }[] {
  const env: { seq: number; at: number }[] = [];
  let maxSeq = -Infinity;
  for (let i = 0; i < readers.length; i += 1) {
    const r = readers[i]!;
    if (Number.isNaN(r.seq)) continue;
    if (env.length === 0 || r.seq > maxSeq) {
      env.push({ seq: r.seq, at: r.at });
      maxSeq = r.seq;
    }
  }
  return env;
}

function firstReaderAtOrAfter(env: readonly { seq: number; at: number }[], seq: number): number {
  let low = 0;
  let high = env.length;
  while (low < high) {
    const mid = (low + high) >>> 1;
    if (env[mid]!.seq < seq) low = mid + 1;
    else high = mid;
  }
  return low;
}

/** Which of my messages carry a receipt (`receiptTargets`): my newest read one, and my newest delivered
 * one when it is newer. From the newest back to the newest read one: O(tail), not O(window). */
export function receiptTargets(
  messages: readonly HomeMessage[],
  deliveries: ReadonlyMap<string, Delivery>,
): Map<string, { receipt: "read" | "delivered"; at?: number }> {
  let read: { index: number; id: string; at: number } | undefined;
  let delivered: { index: number; id: string } | undefined;
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    const message = messages[index]!;
    if (message.retracted) continue;
    const delivery = deliveries.get(message.id);
    if (!delivery) continue;
    if (delivery.state === "read") {
      read = { index, id: message.id, at: delivery.at };
      break;
    }
    if (delivery.state === "delivered" && !delivered) delivered = { index, id: message.id };
  }
  const out = new Map<string, { receipt: "read" | "delivered"; at?: number }>();
  if (read) out.set(read.id, { receipt: "read", at: read.at });
  if (delivered && delivered.index > (read?.index ?? -1)) out.set(delivered.id, { receipt: "delivered" });
  return out;
}

/** The transcript's messages in order: the confirmed ones, my pending sends after them, then a running reply. */
export function orderedMessages(data: TranscriptData, now: number): HomeMessage[] {
  const last = data.messages.at(-1)?.seq ?? 0;
  const pending = pendingMessages(data.pending ?? [], data.conversation.id, data.me, last);
  const all = pending.length ? [...data.messages, ...pending] : [...data.messages];
  if (data.draft?.text) {
    all.push({
      id: `${STREAM_PREFIX}${data.draft.turn}`,
      conversation: data.conversation.id,
      seq: last + pending.length + 1,
      author: data.draft.participant,
      createdAt: now,
      retracted: false,
      parts: [{ type: "text", text: data.draft.text, mentions: [] }],
      reactions: [],
    });
  }
  return all;
}

/** Rows already derived, per message: a message whose inputs did not change (itself, its neighbours,
 * its delivery and receipt, its thread, the row above it) keeps its rows, so a send, a typing change
 * or a receipt that moves re-derives only the messages around the change. View state only. */
export class RowCache {
  private entries = new WeakMap<HomeMessage, { inputs: RowInputs; rows: TranscriptRow[] }>();
  private context?: string;
  private lastMe?: string;
  private lastConversation?: HomeConversation;

  /** The cache for this conversation and cast (by value: an inbox refresh's new objects keep it);
   * another conversation, or a name or kind change, starts it over. */
  use(me: string, conversation: HomeConversation): this {
    if (me === this.lastMe && conversation === this.lastConversation) return this;
    let context = `${me}\u0001${conversation.id}\u0001${conversation.kind}`;
    const participants = conversation.participants;
    for (let i = 0; i < participants.length; i += 1) {
      const person = participants[i]!;
      context += `\u0001${person.id}\u0000${person.name}\u0000${person.kind}`;
    }
    this.lastMe = me;
    this.lastConversation = conversation;
    if (context !== this.context) {
      this.entries = new WeakMap();
      this.context = context;
    }
    return this;
  }

  get(message: HomeMessage, inputs: RowInputs): TranscriptRow[] | undefined {
    const entry = this.entries.get(message);
    if (!entry) return undefined;
    const kept = entry.inputs;
    if (
      kept.prev !== inputs.prev ||
      kept.next !== inputs.next ||
      kept.above !== inputs.above ||
      kept.delivery !== inputs.delivery ||
      kept.readAt !== inputs.readAt ||
      kept.receipt !== inputs.receipt ||
      kept.receiptAt !== inputs.receiptAt ||
      kept.threadPrev !== inputs.threadPrev ||
      kept.threadSelf !== inputs.threadSelf ||
      kept.threadNext !== inputs.threadNext
    ) {
      return undefined;
    }
    return entry.rows;
  }

  /** Zero-allocation lookup for `transcriptRows`: avoids allocating `RowInputs` on a cache hit. */
  getByFields(
    message: HomeMessage,
    prev: HomeMessage | undefined,
    next: HomeMessage | undefined,
    above: TranscriptRow["kind"] | undefined,
    delivery: Delivery["state"] | undefined,
    readAt: number | undefined,
    receipt: "read" | "delivered" | undefined,
    receiptAt: number | undefined,
    threadPrev: string | undefined,
    threadSelf: string | undefined,
    threadNext: string | undefined,
  ): TranscriptRow[] | undefined {
    const entry = this.entries.get(message);
    if (!entry) return undefined;
    const kept = entry.inputs;
    if (
      kept.prev !== prev ||
      kept.next !== next ||
      kept.above !== above ||
      kept.delivery !== delivery ||
      kept.readAt !== readAt ||
      kept.receipt !== receipt ||
      kept.receiptAt !== receiptAt ||
      kept.threadPrev !== threadPrev ||
      kept.threadSelf !== threadSelf ||
      kept.threadNext !== threadNext
    ) {
      return undefined;
    }
    return entry.rows;
  }

  set(message: HomeMessage, inputs: RowInputs, rows: TranscriptRow[]): void {
    this.entries.set(message, { inputs, rows });
  }
}

/** What one message's rows depend on besides the message itself. */
interface RowInputs {
  prev?: HomeMessage;
  next?: HomeMessage;
  above?: TranscriptRow["kind"];
  delivery?: Delivery["state"];
  readAt?: number;
  receipt?: "read" | "delivered";
  receiptAt?: number;
  threadPrev?: string;
  threadSelf?: string;
  threadNext?: string;
}

/** The rows of the conversation (`RowBuilder.rows`). `now` names the day labels (Today, Yesterday).
 * With `cache`, unchanged messages keep their rows (the same objects). */
export function transcriptRows(data: TranscriptData, now: number, cache?: RowCache): TranscriptRow[] {
  const { me, conversation } = data;
  cache?.use(me, conversation);
  const people = new Map<string, HomeParticipant>();
  const participants = conversation.participants;
  for (let i = 0; i < participants.length; i += 1) {
    const person = participants[i]!;
    people.set(person.id, person);
  }
  const group = conversation.kind === "group";
  const hasPending = data.pending !== undefined && data.pending.length > 0;
  const messages: readonly HomeMessage[] =
    !hasPending && !data.draft?.text ? data.messages : orderedMessages(data, now);
  let failed: Set<string> | undefined;
  if (hasPending) {
    const pendingList = data.pending!;
    for (let i = 0; i < pendingList.length; i += 1) {
      const entry = pendingList[i]!;
      if (entry.failed) {
        failed ??= new Set<string>();
        failed.add(entry.key);
      }
    }
  }
  const readers = readersOf(data.readCursors, me);
  const env = readers.length > 0 ? readerEnvelope(readers) : undefined;
  const envLen = env?.length ?? 0;

  // Single pass over `messages`: compute outgoing deliveries using O(1) amortized monotone envelope
  // lookup, cache `threadOf(message)` once per message, and collect `liveRoots`.
  const msgCount = messages.length;
  const messageDeliveries: (Delivery | undefined)[] = [];
  const threadRoots: (string | undefined)[] = [];
  let liveRoots: Set<string> | undefined;
  let envIdx = 0;
  let prevSeq = -Infinity;
  for (let i = 0; i < msgCount; i += 1) {
    const message = messages[i]!;
    const root = threadOf(message);
    threadRoots.push(root);
    if (root !== undefined && !message.retracted) {
      liveRoots ??= new Set<string>();
      liveRoots.add(root);
    }
    if (message.author !== me) {
      messageDeliveries.push(undefined);
      continue;
    }
    if (message.id.startsWith(PENDING_PREFIX)) {
      messageDeliveries.push(
        failed?.has(message.id.slice(PENDING_PREFIX.length)) ? { state: "failed" } : { state: "sending" },
      );
    } else if (envLen === 0) {
      messageDeliveries.push({ state: "delivered" });
    } else {
      const seq = message.seq;
      if (Number.isNaN(seq)) {
        messageDeliveries.push({ state: "delivered" });
      } else {
        if (seq < prevSeq) {
          envIdx = firstReaderAtOrAfter(env!, seq);
        } else {
          while (envIdx < envLen && env![envIdx]!.seq < seq) envIdx += 1;
        }
        prevSeq = seq;
        messageDeliveries.push(envIdx < envLen ? { state: "read", at: env![envIdx]!.at } : { state: "delivered" });
      }
    }
  }

  // Receipt targets: walk backwards from newest message to newest read one (at most 2 targets, no Map).
  let readReceiptId: string | undefined;
  let readReceiptAt: number | undefined;
  let readReceiptIndex = -1;
  let deliveredReceiptId: string | undefined;
  let deliveredReceiptIndex = -1;
  for (let index = msgCount - 1; index >= 0; index -= 1) {
    const message = messages[index]!;
    if (message.retracted) continue;
    const delivery = messageDeliveries[index];
    if (!delivery) continue;
    if (delivery.state === "read") {
      readReceiptId = message.id;
      readReceiptAt = delivery.at;
      readReceiptIndex = index;
      break;
    }
    if (delivery.state === "delivered" && deliveredReceiptId === undefined) {
      deliveredReceiptId = message.id;
      deliveredReceiptIndex = index;
    }
  }
  if (deliveredReceiptIndex <= readReceiptIndex) deliveredReceiptId = undefined;

  const hasLiveRoots = liveRoots !== undefined;
  const threadAt = (index: number): string | undefined => {
    if (index < 0 || index >= msgCount) return undefined;
    const root = threadRoots[index];
    if (root !== undefined) return root;
    return hasLiveRoots && liveRoots!.has(messages[index]!.id) ? messages[index]!.id : undefined;
  };

  const rows: TranscriptRow[] = [];
  if (data.hasOlder) rows.push({ kind: "older", key: "older", gap: 0, loading: data.loadingOlder === true });
  let prev: HomeMessage | undefined;
  let prevThread: string | undefined;
  let currThread: string | undefined = msgCount > 0 ? threadAt(0) : undefined;
  for (let index = 0; index < msgCount; index += 1) {
    const message = messages[index]!;
    const next = index + 1 < msgCount ? messages[index + 1] : undefined;
    const nextThread = next ? threadAt(index + 1) : undefined;
    const last = rows.length > 0 ? rows[rows.length - 1]!.kind : undefined;
    const delivery = messageDeliveries[index];
    const deliveryState = delivery?.state;
    const deliveryReadAt = delivery?.state === "read" ? delivery.at : undefined;
    let receiptKind: "read" | "delivered" | undefined;
    let receiptAt: number | undefined;
    if (deliveredReceiptId !== undefined && message.id === deliveredReceiptId) {
      receiptKind = "delivered";
    } else if (readReceiptId !== undefined && message.id === readReceiptId) {
      receiptKind = "read";
      receiptAt = readReceiptAt;
    }

    if (cache) {
      const kept = cache.getByFields(
        message,
        prev,
        next,
        last,
        deliveryState,
        deliveryReadAt,
        receiptKind,
        receiptAt,
        prevThread,
        currThread,
        nextThread,
      );
      if (kept) {
        for (let k = 0; k < kept.length; k += 1) rows.push(kept[k]!);
        prev = message;
        prevThread = currThread;
        currThread = nextThread;
        continue;
      }
    }

    const own: TranscriptRow[] = [];
    const outgoing = message.author === me;
    const rootSelf = threadRoots[index];
    let gap: number;
    if (!prev || message.createdAt - prev.createdAt > SEPARATOR_GAP_MS) {
      own.push({ kind: "separator", key: `sep:${message.id}`, gap: prev ? 0 : 12, at: message.createdAt });
      gap = 0;
    } else if (rootSelf && rootSelf === prev.id) {
      // Right under its root: 2.5 under the bubble, 4 under a receipt, 3.5 under a label.
      gap = last === "bubble" ? 2.5 : last === "receipt" ? 4 : 3.5;
    } else if (prevThread !== currThread) {
      gap = 32;
    } else if (prev.author === message.author && message.createdAt - prev.createdAt < GROUP_GAP_MS) {
      gap = 3;
    } else if (prev.author === message.author && currThread) {
      gap = 32;
    } else {
      gap = 8;
    }
    // Under a receipt the receipt row takes the place of the gap: the next bubble sits 4 under it.
    if (own.length === 0 && last === "receipt" && gap > 4) gap = 4;

    if (message.retracted) {
      own.push({ kind: "unsent", key: `unsent:${message.id}`, gap: Math.max(gap, 8), outgoing });
    } else {
      const sameWithNext =
        next !== undefined &&
        message.author === next.author &&
        Math.abs(next.createdAt - message.createdAt) < GROUP_GAP_MS &&
        !next.retracted &&
        currThread === nextThread;
      const sameWithPrev =
        prev !== undefined &&
        prev.author === message.author &&
        Math.abs(message.createdAt - prev.createdAt) < GROUP_GAP_MS &&
        !prev.retracted &&
        prevThread === currThread;
      const lastOfGroup = !sameWithNext;
      const startsRun = !sameWithPrev;
      const inGroup = group && !outgoing;
      const authorPerson = people.get(message.author);
      const sender = inGroup ? authorPerson : undefined;
      if (sender?.name && startsRun) {
        own.push({ kind: "name", key: `name:${message.id}`, gap, participant: sender });
        gap = 1;
      }
      const markdown = authorPerson?.kind === "agent";
      const streaming = message.id.startsWith(STREAM_PREFIX) || undefined;
      const parts = message.parts;
      const partCount = parts.length;
      if (partCount === 1) {
        let reactions = message.reactions;
        if (reactions.length > 0) {
          let allMatch = true;
          for (let r = 0; r < reactions.length; r += 1) {
            const pi = reactions[r]!.partIndex;
            if (pi < 0 || pi >= 1) {
              allMatch = false;
              break;
            }
          }
          if (!allMatch) reactions = reactions.filter((reaction) => reaction.partIndex >= 0 && reaction.partIndex < 1);
        }
        let partGap = gap;
        if (reactions.length) partGap = (partGap >= 32 ? partGap - 5 : partGap) + 27.5;
        own.push({
          kind: "bubble",
          key: `part:${message.id}:0`,
          gap: partGap,
          message,
          parts: [parts[0]!],
          partIndex: 0,
          outgoing,
          tail: lastOfGroup,
          avatar: inGroup && lastOfGroup ? sender : undefined,
          indent: inGroup,
          delivery,
          reactions,
          markdown,
          streaming,
        });
      } else if (partCount > 1) {
        // Text parts are a bubble each; a run of attachments is one row of media.
        const chunks: { index: number; parts: HomePart[] }[] = [];
        for (let partIndex = 0; partIndex < partCount; partIndex += 1) {
          const part = parts[partIndex]!;
          const open = chunks.length > 0 ? chunks[chunks.length - 1] : undefined;
          if (!isTextLike(part) && open && !isTextLike(open.parts[0]!)) open.parts.push(part);
          else chunks.push({ index: partIndex, parts: [part] });
        }
        const chunkCount = chunks.length;
        for (let chunkIndex = 0; chunkIndex < chunkCount; chunkIndex += 1) {
          const chunk = chunks[chunkIndex]!;
          const end = chunk.index + chunk.parts.length;
          const reactions = message.reactions.length
            ? message.reactions.filter((reaction) => reaction.partIndex >= chunk.index && reaction.partIndex < end)
            : message.reactions;
          let partGap = chunkIndex === 0 ? gap : 3;
          // A tapback badge takes 27.5 over its part (a thread change above it is 5 less).
          if (reactions.length) partGap = (partGap >= 32 ? partGap - 5 : partGap) + 27.5;
          const final = chunkIndex === chunkCount - 1;
          own.push({
            kind: "bubble",
            key: `part:${message.id}:${chunk.index}`,
            gap: partGap,
            message,
            parts: chunk.parts,
            partIndex: chunk.index,
            outgoing,
            tail: lastOfGroup && final,
            avatar: inGroup && lastOfGroup && final ? sender : undefined,
            indent: inGroup,
            delivery,
            reactions,
            markdown,
            streaming,
          });
        }
      }
      if (message.editedAt) own.push({ kind: "label", key: `edited:${message.id}`, gap: 1, outgoing, label: "edited" });
      if (deliveryState === "failed")
        own.push({ kind: "label", key: `failed:${message.id}`, gap: 1, outgoing, label: "notDelivered" });
      if (receiptKind !== undefined) {
        own.push(
          receiptAt !== undefined
            ? { kind: "receipt", key: `receipt:${message.id}`, gap: 0, receipt: receiptKind, at: receiptAt }
            : { kind: "receipt", key: `receipt:${message.id}`, gap: 0, receipt: receiptKind },
        );
      }
    }
    if (cache) {
      cache.set(
        message,
        {
          prev,
          next,
          above: last,
          delivery: deliveryState,
          readAt: deliveryReadAt,
          receipt: receiptKind,
          receiptAt,
          threadPrev: prevThread,
          threadSelf: currThread,
          threadNext: nextThread,
        },
        own,
      );
    }
    for (let k = 0; k < own.length; k += 1) rows.push(own[k]!);
    prev = message;
    prevThread = currThread;
    currThread = nextThread;
  }
  // Others typing, without anyone whose reply already shows as its bubble.
  const typing = data.typing;
  if (typing && typing.length > 0) {
    const writer = data.draft?.text ? data.draft.participant : undefined;
    const typists: string[] = [];
    for (let i = 0; i < typing.length; i += 1) {
      const id = typing[i]!;
      if (id !== me && id !== writer) typists.push(id);
    }
    if (typists.length > 0) {
      const last = rows.length > 0 ? rows[rows.length - 1]!.kind : undefined;
      rows.push({
        kind: "typing",
        key: "typing",
        gap: last === "bubble" || last === "unsent" ? 14 : 0,
        participants: typists,
      });
    }
  }
  return rows;
}

/** The participant ids the typing row names, as the a11y line reads them. */
export function typingNames(participants: readonly string[], people: ReadonlyMap<string, HomeParticipant>): string[] {
  return participants.map((id) => people.get(id)?.name ?? id);
}
