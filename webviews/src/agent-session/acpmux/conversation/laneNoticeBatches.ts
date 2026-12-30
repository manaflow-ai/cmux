import { isLineRow, LANE_NOTICE_BATCH, type AcpmuxRow } from "../model";
import { PrefixFilter, keptWith } from "./prefixFlatMap";
import { noticeRowLook } from "./noticeRowLook";
import { inboxText, senderKey, type InboxNotice } from "./inboxNotice";
import {
  laneNotice,
  type LaneNotice,
  type LaneNoticeDelivery,
  type LaneNoticeKind,
  type LaneNoticeThread,
} from "./laneReport";
type LaneNoticeVerdict = NonNullable<LaneNotice["verdict"]>;

export type LaneNoticeBatch = NonNullable<AcpmuxRow["laneNoticeBatch"]>;

const rowNoticeCache = new WeakMap<object, LaneNotice | undefined>();

const inboxLaneNotice = (notice: InboxNotice): LaneNotice => {
  const threads: LaneNoticeThread[] = notice.threads.map((thread) => {
    const messages = thread.messages?.map((message) => ({
      sender: message.from,
      ...(message.sender && { lookup: senderKey(message.from, message.sender) }),
      text: message.text,
      ...(message.promptId ? { promptId: message.promptId } : {}),
      ...(message.unverified ? { unverified: message.unverified } : {}),
      ...(message.harness ? { harness: message.harness } : {}),
      ...(message.sender?.session ? { session: message.sender.session } : {}),
      ...(message.at !== undefined ? { at: message.at } : {}),
    }));
    const sender = messages?.at(-1)?.sender ?? thread.from.at(-1) ?? "inbox";
    const lookup = messages?.length ? messages.at(-1)!.lookup : thread.sender && senderKey(sender, thread.sender);
    const preview = messages?.at(-1)?.text ?? thread.preview;
    return {
      id: thread.threadId,
      sender,
      ...(lookup && { lookup }),
      ...(thread.sender && { senderRecord: thread.sender }),
      ...(preview ? { preview } : {}),
      ...(!messages?.length && thread.newest !== undefined ? { newest: thread.newest } : {}),
      ...(messages?.length ? { messages } : {}),
      ...(thread.label ? { label: thread.label } : {}),
      ...(thread.promptIds.length ? { promptIds: thread.promptIds } : {}),
      // The thread's session, else its sender record's (acpmux may name it only there).
      ...((thread.fromSession ?? thread.sender?.session)
        ? { fromSession: thread.fromSession ?? thread.sender?.session }
        : {}),
      ...(thread.fromHarness ? { fromHarness: thread.fromHarness } : {}),
      ...(thread.unverified ? { unverified: thread.unverified } : {}),
      ...(thread.notice && noticeRowLook() !== "off" && { notice: thread.notice }),
      count: thread.count,
    };
  });
  let preview = "";
  const seenPreview = new Set<string>();
  for (let i = 0; i < threads.length; i += 1) {
    const sender = threads[i]!.sender;
    if (!sender || seenPreview.has(sender)) continue;
    seenPreview.add(sender);
    if (preview) preview += ", ";
    preview += sender;
  }
  return {
    kind: "inbox",
    preview,
    body: inboxText(notice),
    threads,
  };
};

/// Parse only the immutable incoming message object. laneNotice itself caches the presentation in a
/// WeakMap, so this remains constant-time when a transcript token updates around an unchanged row.
export const noticeOf = (row: AcpmuxRow): LaneNotice | undefined => {
  // A person's prompt (a guest's held or declined one, or any row with its author) is never a
  // notice, whatever its text looks like: laneReport.ts `laneNotice` says the same of its message.
  const queued = row.queuedMessage;
  if (queued?.person || queued?.held || queued?.declined) return undefined;
  const incoming = row.incoming;
  if (incoming?.kind !== "message" && incoming?.kind !== "inbox") return undefined;
  const cacheKey = incoming.kind === "message" ? incoming.message : row;
  const cached = rowNoticeCache.get(cacheKey);
  if (cached !== undefined || rowNoticeCache.has(cacheKey)) return cached;
  if (incoming.kind === "inbox") {
    const parsed = inboxLaneNotice(incoming.notice);
    rowNoticeCache.set(cacheKey, parsed);
    return parsed;
  }
  const message = incoming.message;
  // Older inbox payloads strip their visible marker while retaining structured threads. Prefix a
  // private parser copy once; the original message object remains the renderer's source of truth.
  const parsed = laneNotice(
    message.noticeThreads && !message.text.trimStart().startsWith("[inbox]")
      ? { ...message, text: `[inbox] ${message.text}` }
      : message,
  );
  rowNoticeCache.set(cacheKey, parsed);
  return parsed;
};

const batchOf = (row: AcpmuxRow): LaneNoticeBatch | undefined => row.laneNoticeBatch;
type DeliveryPhase = "waiting" | "delivered";
const deliveryPhase = (row: AcpmuxRow): DeliveryPhase =>
  row.kind === "queuedMessage" || row.steer === "waiting" ? "waiting" : "delivered";
const phaseOf = (row: AcpmuxRow): DeliveryPhase => {
  const batch = batchOf(row);
  return batch ? deliveryPhase(batch.rows[0]!) : deliveryPhase(row);
};

let version = 0;
const extensionCache = new WeakMap<AcpmuxRow, WeakMap<AcpmuxRow, AcpmuxRow>>();
const listCache = new WeakMap<readonly AcpmuxRow[], readonly AcpmuxRow[]>();
/// `offsets`: where each source row's drawn rows start, the end last; the delivered (folded)
/// projection's only (projectInboxRows reuses it), the flat one has none. A delivered projection that
/// draws every row as it is holds none either: row `i` starts at `i`, so an update of a
/// long chat with no inbox makes no array of its length.
type InboxProjection = { rows: readonly AcpmuxRow[]; offsets?: readonly number[] };
const inboxFlattenCache = new WeakMap<readonly AcpmuxRow[], InboxProjection>();
// Waiting rows already have an outer fold; delivered notices need their own. Search and display
// may use the same source array, so their flat and folded projections cannot share a cache.
const deliveredInboxCache = new WeakMap<readonly AcpmuxRow[], InboxProjection>();
const inboxChildrenCache = new WeakMap<AcpmuxRow, readonly AcpmuxRow[]>();

function counts(rows: readonly AcpmuxRow[]): Partial<Record<LaneNoticeVerdict, number>> {
  const result: Partial<Record<LaneNoticeVerdict, number>> = {};
  for (const row of rows) {
    const verdict = noticeOf(row)?.verdict;
    if (verdict) result[verdict] = (result[verdict] ?? 0) + 1;
  }
  return result;
}

function threadList(rows: readonly AcpmuxRow[]): readonly { id: string; sender: string }[] {
  const seen = new Set<string>();
  const result: { id: string; sender: string }[] = [];
  for (const row of rows) {
    for (const thread of noticeOf(row)?.threads ?? []) {
      if (!thread.id || seen.has(thread.id)) continue;
      seen.add(thread.id);
      result.push(thread);
    }
  }
  return result;
}

const bodyKey = (sender: string, text: string): string => `${sender.trim().toLocaleLowerCase()}\u0000${text.trim()}`;

const inboxDeliveries = (thread: LaneNoticeThread): readonly LaneNoticeDelivery[] =>
  thread.messages?.length
    ? thread.messages
    : [
        {
          sender: thread.sender,
          ...(thread.lookup && { lookup: thread.lookup }),
          text: thread.newest ?? thread.preview ?? "",
          ...(thread.promptIds?.length === 1 ? { promptId: thread.promptIds[0] } : {}),
          ...(thread.unverified ? { unverified: thread.unverified } : {}),
        },
      ];

/** Parse one immutable notice once. These are display children, never turn/queue anchors. */
function inboxChildren(row: AcpmuxRow, notice: LaneNotice): readonly AcpmuxRow[] {
  const cached = inboxChildrenCache.get(row);
  if (cached) return cached;
  const children: AcpmuxRow[] = [];
  for (const thread of notice.threads ?? []) {
    // A tool's notice (acpmux notice_read.rs) is one line for its thread: its newest message, its
    // detector's name and severity, its title and its repeats (Leo, 2026-11-25, on a row per relayed
    // `[notice from now on HOST · FIRE] …`: "how can we improve this?").
    const tool = thread.notice;
    const all = inboxDeliveries(thread);
    const deliveries = tool ? all.slice(-1) : all;
    for (const [index, delivery] of deliveries.entries()) {
      children.push({
        id: `${row.id}:inbox:${thread.id}:${index}`,
        version: row.version,
        at: row.at,
        kind: "user",
        text: delivery.text,
        untyped: true,
        inboxDelivery: true,
        inboxSource: row.id,
        ...(row.steer ? { steer: row.steer } : {}),
        ...(!thread.messages?.length
          ? {
              inboxThread: {
                threadId: thread.id,
                ...(thread.label ? { label: thread.label } : {}),
                sender: delivery.sender,
                preview: thread.preview ?? delivery.text,
                ...(thread.newest !== undefined ? { newest: thread.newest } : {}),
                count: thread.count ?? 1,
                promptIds: thread.promptIds ?? [],
                ...(thread.fromSession ? { fromSession: thread.fromSession } : {}),
                ...(thread.fromHarness ? { fromHarness: thread.fromHarness } : {}),
                ...(delivery.unverified ? { unverified: delivery.unverified } : {}),
                ...(thread.senderRecord ? { senderRecord: { ...thread.senderRecord } } : {}),
              },
            }
          : {}),
        incoming: {
          kind: "message",
          message: tool
            ? {
                name: tool.sender,
                text: delivery.text,
                raw: delivery.text,
                threadId: thread.id,
                ...(delivery.promptId ? { msgId: delivery.promptId } : {}),
                notice: {
                  // The line names the detector, not the machine it ran on (Mochi's spec, from
                  // Leo's screenshot): the opened text still says the host.
                  sender: tool.sender,
                  severity: tool.severity,
                  title: tool.title,
                  links: [],
                  ...(tool.repeats > 1 ? { repeats: tool.repeats } : {}),
                  ...((tool.lastAt ?? delivery.at) !== undefined ? { lastAt: tool.lastAt ?? delivery.at } : {}),
                },
                ...(delivery.at !== undefined ? { at: delivery.at } : {}),
              }
            : {
                name: delivery.sender,
                ...(delivery.lookup && { lookup: delivery.lookup }),
                text: delivery.text,
                raw: delivery.text,
                threadId: thread.id,
                ...(delivery.promptId ? { msgId: delivery.promptId } : {}),
                ...(delivery.session
                  ? { sessionId: delivery.session }
                  : thread.fromSession && delivery.sender === thread.sender
                    ? { sessionId: thread.fromSession }
                    : {}),
                ...(delivery.harness
                  ? { harness: delivery.harness }
                  : thread.fromHarness && delivery.sender === thread.sender
                    ? { harness: thread.fromHarness }
                    : {}),
                ...(delivery.unverified ? { unverified: delivery.unverified } : {}),
                ...(delivery.at !== undefined ? { at: delivery.at } : {}),
              },
        },
      });
    }
  }
  inboxChildrenCache.set(row, children);
  return children;
}

/// Preserve a queued wrapper's single action target on the first delivery that survives shared
/// inbox dedupe. The source prompt may duplicate an earlier direct message, so attaching it before
/// filtering could leave the retained rows without Send now/Dismiss.
function attachQueueSource(row: AcpmuxRow, children: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  if (!row.queuedMessage || children.length === 0) return children;
  const first = children[0]!;
  if (first.inboxQueue?.promptId === row.queuedMessage.promptId) return children;
  return [{ ...first, inboxQueue: row.queuedMessage }, ...children.slice(1)];
}

const projectedBatches = new WeakMap<AcpmuxRow, { children: readonly AcpmuxRow[]; row: AcpmuxRow }>();

function sameRowRefs(a: readonly AcpmuxRow[], b: readonly AcpmuxRow[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function projectedBatch(row: AcpmuxRow, children: readonly AcpmuxRow[]): AcpmuxRow {
  const held = projectedBatches.get(row);
  if (held && sameRowRefs(held.children, children)) return held.row;
  const threads = new Map<string, { id: string; sender: string }>();
  const joined: string[] = [];
  let text = "";
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    if (i > 0) text += "\n";
    if (child.text) text += child.text;
    joined.push(child.id);
    if (child.joined) {
      for (let j = 0; j < child.joined.length; j += 1) joined.push(child.joined[j]!);
    }
    const message = child.incoming?.kind === "message" ? child.incoming.message : undefined;
    if (!message) continue;
    const id = message.threadId ?? child.id;
    threads.set(id, { id, sender: message.name });
  }
  const result: AcpmuxRow = {
    ...row,
    kind: LANE_NOTICE_BATCH,
    incoming: undefined,
    version: ++version,
    text,
    joined,
    inboxDeliveryBatch: true,
    laneNoticeBatch: { kind: "inbox", verdicts: {}, rows: children, threads: [...threads.values()] },
  };
  projectedBatches.set(row, { children, row: result });
  return result;
}

/// The messages a drawn row adds to a turn's "Received N messages" row, or undefined for a row
/// that ends it (Leo, 2026-11-02, on "3 inbox threads <names>", "Received 2 messages" and "2 inbox
/// threads <names>" stacked in one turn: "can't we simply just display most of these as recieved x
/// messages and all of them get revealed then we can expand the messages"): a delivered inbox batch
/// (its messages, one row each) and another agent's delivered received line. A lane report, a
/// person's message and one that still waits stay rows of their own.
function receivedMessages(row: AcpmuxRow): readonly AcpmuxRow[] | undefined {
  const batch = row.laneNoticeBatch;
  if (row.kind === LANE_NOTICE_BATCH)
    return batch?.kind === "inbox" && batch.rows.length && deliveryPhase(batch.rows[0]!) === "delivered"
      ? batch.rows
      : undefined;
  if (row.kind !== "user" || row.incoming?.kind !== "message" || !isLineRow(row)) return undefined;
  if (row.queuedMessage || deliveryPhase(row) === "waiting" || row.incoming.message.fromPerson) return undefined;
  // An inbox delivery's sender may be named "inbox"; any other notice (a lane report) is its own row.
  if (!row.inboxDelivery && noticeOf(row)) return undefined;
  return [row];
}

/// Whether a transcript row, before the display projection, draws in a "Received N messages" row:
/// an inbox notice, or another agent's delivered message that is no lane report (messageRuns.ts
/// leaves a run of these to that row).
export function joinsReceivedRow(row: AcpmuxRow): boolean {
  if (row.kind !== "user" || !isLineRow(row) || row.queuedMessage || deliveryPhase(row) === "waiting") return false;
  if (row.incoming?.kind === "inbox") return true;
  if (row.incoming?.kind !== "message" || row.incoming.message.fromPerson) return false;
  return (noticeOf(row)?.kind ?? "inbox") === "inbox";
}

const receivedRuns = new WeakMap<AcpmuxRow, { parts: readonly AcpmuxRow[]; row: AcpmuxRow }>();

/// One "Received N messages" row for drawn rows next to each other that each carry received
/// messages (`receivedMessages`), the one made before while they are the same rows: an inbox batch
/// (LaneNoticeBatch.tsx) of every message, under the first part's id when that is a batch.
function receivedRun(parts: readonly AcpmuxRow[]): AcpmuxRow {
  const first = parts[0]!;
  const held = receivedRuns.get(first);
  if (held && sameRowRefs(held.parts, parts)) return held.row;
  const id = first.kind === LANE_NOTICE_BATCH ? first.id : `received:${first.id}`;
  const rows: AcpmuxRow[] = [];
  // Find reaches every part and message through it (chatFind.ts).
  const joined = new Set<string>();
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    joined.add(part.id);
    if (part.joined) {
      for (let j = 0; j < part.joined.length; j += 1) joined.add(part.joined[j]!);
    }
    const msgs = receivedMessages(part);
    if (msgs) {
      for (let m = 0; m < msgs.length; m += 1) rows.push(msgs[m]!);
    }
  }
  const threads = new Map<string, { id: string; sender: string }>();
  let text = "";
  for (let i = 0; i < rows.length; i += 1) {
    const member = rows[i]!;
    if (i > 0) text += "\n";
    if (member.text) text += member.text;
    joined.add(member.id);
    if (member.joined) {
      for (let j = 0; j < member.joined.length; j += 1) joined.add(member.joined[j]!);
    }
    const message = member.incoming?.kind === "message" ? member.incoming.message : undefined;
    if (message) {
      const thread = message.threadId ?? member.id;
      threads.set(thread, { id: thread, sender: message.name });
    }
  }
  joined.delete(id);
  const row: AcpmuxRow = {
    ...first,
    id,
    kind: LANE_NOTICE_BATCH,
    incoming: undefined,
    inboxDelivery: undefined,
    inboxThread: undefined,
    inboxQueue: undefined,
    version: ++version,
    text,
    joined: [...joined],
    inboxDeliveryBatch: true,
    laneNoticeBatch: { kind: "inbox", verdicts: {}, rows, threads: [...threads.values()] },
  };
  receivedRuns.set(first, { parts, row });
  return row;
}

/** Display-only projection: every leaf shares one duplicate context, including leaves inside
 * batches. Source rows keep their turn and queue identity. A batch keeps its one quiet fold, but
 * its children are flat received rows; no harness wrapper is passed to the message renderer.
 */
export function flattenInboxRows(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  return projectAllInboxRows(rows, false);
}

function projectAllInboxRows(rows: readonly AcpmuxRow[], foldNotices: boolean): readonly AcpmuxRow[] {
  const cache = foldNotices ? deliveredInboxCache : inboxFlattenCache;
  const cached = cache.get(rows);
  if (cached) return cached.rows;
  // A chat with no inbox row and, folded, no two received lines next to each other draws its rows
  // as they are: found from a pass that reads only the rows a snapshot changed (prefixFlatMap.ts),
  // not by reading every row of a long chat on each event.
  if ((foldNotices ? foldedInboxMarks : flatInboxMarks).read(rows).items.length === 0) {
    cache.set(rows, { rows });
    return rows;
  }
  const deliveredIds = new Set<string>();
  const deliveredBodies = new Set<string>();
  let hasInbox = false;
  const collect = (members: readonly AcpmuxRow[]) => {
    for (const row of members) {
      // A closed message-run line holds its received lines (messageRuns.ts): their ids count as drawn.
      if (row.messageRun?.messages) {
        for (const id of row.messageRun.messages) deliveredIds.add(id);
        continue;
      }
      if (row.laneNoticeBatch) {
        if (row.laneNoticeBatch.kind === "inbox") hasInbox = true;
        collect(row.laneNoticeBatch.rows);
        continue;
      }
      if (noticeOf(row)?.kind === "inbox" || row.inboxDelivery) {
        hasInbox = true;
        continue;
      }
      const message = row.incoming?.kind === "message" ? row.incoming.message : undefined;
      if (!message) continue;
      for (const id of [row.queuedMessage?.promptId, row.steerPromptId, message.msgId]) if (id) deliveredIds.add(id);
      deliveredBodies.add(bodyKey(message.name, message.text));
    }
  };
  collect(rows);
  // Two received lines next to each other gather into one row even with no notice among them.
  const gathersLines =
    foldNotices && !hasInbox && rows.some((row, i) => i > 0 && receivedMessages(row) && receivedMessages(rows[i - 1]!));
  if (!hasInbox && !gathersLines) {
    cache.set(rows, { rows });
    return rows;
  }
  const seenIds = new Set<string>();
  const seenBodies = new Set<string>();
  // A delivery is its prompt: its own msgId, else the prompt ids of the preview-only thread it
  // stands for. Its sender and text identify it only when it names no prompt: a cleaned preview
  // can be empty, and two threads from one sender would then be one (review of cmux#37653).
  const keepDelivery = (child: AcpmuxRow): boolean => {
    const message = child.incoming?.kind === "message" ? child.incoming.message : undefined;
    if (!message) return false;
    const ids = message.msgId ? [message.msgId] : (child.inboxThread?.promptIds ?? []);
    if (ids.length) {
      if (ids.every((id) => deliveredIds.has(id) || seenIds.has(id))) return false;
      for (const id of ids) seenIds.add(id);
      return true;
    }
    const body = bodyKey(message.name, message.text);
    if (deliveredBodies.has(body) || seenBodies.has(body)) return false;
    seenBodies.add(body);
    return true;
  };
  const offsets: number[] = [];
  const project = (members: readonly AcpmuxRow[], insideInbox = false): AcpmuxRow[] => {
    const out: AcpmuxRow[] = [];
    const push = (row: AcpmuxRow) => {
      if (row.laneNoticeBatch?.kind === "inbox") {
        const children = project(row.laneNoticeBatch.rows, true);
        // A batch of one message is that message's own line: a head over a lone row names its
        // sender twice.
        if (insideInbox || children.length === 1) out.push(...children);
        else if (children.length) out.push(projectedBatch(row, children));
        return;
      }
      const notice = noticeOf(row);
      if (notice?.kind === "inbox") {
        const parsed = inboxChildren(row, notice);
        // A notice whose text named no thread this page can read keeps its own line, its text whole
        // behind the chevron: never no row at all (router-review on cmux#34320).
        if (!parsed.length) {
          out.push(row);
          return;
        }
        const children = attachQueueSource(row, parsed.filter(keepDelivery));
        if (foldNotices && !insideInbox && children.length > 1) out.push(projectedBatch(row, children));
        else out.push(...children);
      } else if (row.inboxDelivery) {
        if (keepDelivery(row)) out.push(row);
      } else {
        out.push(row);
      }
    };
    // Drawn rows next to each other that carry received messages, from `out[run.at]` on, and the
    // offset of the source row that began them: one row (`receivedRun`) once a row that ends them
    // comes. That row is the first source row's; the rest draw nothing of their own.
    let run: { at: number; offset: number } | undefined;
    const endRun = () => {
      if (run && out.length - run.at > 1) {
        const parts = out.splice(run.at);
        out.push(receivedRun(parts));
        for (let at = run.offset + 1; at < offsets.length; at += 1) offsets[at] = run.at + 1;
      }
      run = undefined;
    };
    const gathers = foldNotices && !insideInbox;
    for (const row of members) {
      if (!insideInbox) offsets.push(out.length);
      if (!gathers) {
        push(row);
        continue;
      }
      const from = out.length;
      push(row);
      if (out.length === from) continue;
      if (out.length === from + 1 && receivedMessages(out[from]!)) {
        run ??= { at: from, offset: offsets.length - 1 };
        continue;
      }
      // A row that ends the run: the run draws first, then this row.
      const drawn = out.splice(from);
      endRun();
      offsets[offsets.length - 1] = out.length;
      out.push(...drawn);
    }
    if (gathers) endRun();
    return out;
  };
  const out = project(rows);
  const result = out.length === rows.length && out.every((row, index) => row === rows[index]) ? rows : out;
  offsets.push(out.length);
  cache.set(rows, { rows: result, offsets });
  return result;
}

/// Whether a row is or holds an inbox notice or delivery (projectAllInboxRows' `collect`).
function holdsInbox(row: AcpmuxRow): boolean {
  if (row.laneNoticeBatch) return row.laneNoticeBatch.kind === "inbox" || row.laneNoticeBatch.rows.some(holdsInbox);
  return noticeOf(row)?.kind === "inbox" || !!row.inboxDelivery;
}
/// The rows that keep a projection from being the rows as they are: inbox rows, and folded, a
/// received line right after another.
const flatInboxMarks = new PrefixFilter<AcpmuxRow>(holdsInbox);
const foldedInboxMarks = new PrefixFilter<AcpmuxRow>(
  (row, index, rows) =>
    holdsInbox(row) ||
    (index > 0 && receivedMessages(row) !== undefined && receivedMessages(rows[index - 1]!) !== undefined),
);

/** Reuse the display projection of the turn prefix that turnViewFrom already reused. Streaming
 * only changes assistant/tool rows: when the tail's incoming rows are the same immutable objects,
 * no delivery index is rebuilt and historical messages are neither visited nor reparsed. A new,
 * removed or updated message rebuilds the shared duplicate context once, across the whole list.
 * All reuse is keyed by source object identity, never row IDs shared by different chats.
 */
export function projectInboxRows(
  rows: readonly AcpmuxRow[],
  previous?: readonly AcpmuxRow[],
  reusedRows = 0,
): readonly AcpmuxRow[] {
  const cached = deliveredInboxCache.get(rows);
  if (cached) return cached.rows;
  const held = previous && deliveredInboxCache.get(previous);
  if (!previous || !held || reusedRows > Math.min(rows.length, previous.length)) return projectAllInboxRows(rows, true);
  // A message-run line that holds received messages counts too (`collect`): a new one rebuilds.
  const relevant = (row: AcpmuxRow) =>
    row.laneNoticeBatch !== undefined ||
    row.incoming?.kind === "message" ||
    row.incoming?.kind === "inbox" ||
    Boolean(row.messageRun?.messages?.length);
  // A message right after another (`next`) draws in one "Received N messages" row with it
  // (`receivedRun`): the same messages next to the same neighbours reuse their rows.
  const oldMessages: { row: AcpmuxRow; index: number; next: boolean }[] = [];
  for (let i = reusedRows; i < previous.length; i += 1)
    if (relevant(previous[i]!))
      oldMessages.push({ row: previous[i]!, index: i, next: i > 0 && relevant(previous[i - 1]!) });
  let at = 0;
  for (let i = reusedRows; i < rows.length; i += 1) {
    if (!relevant(rows[i]!)) continue;
    const old = oldMessages[at++];
    if (old?.row !== rows[i] || old.next !== (i > 0 && relevant(rows[i - 1]!))) return projectAllInboxRows(rows, true);
  }
  if (at !== oldMessages.length) return projectAllInboxRows(rows, true);
  // The last projection drew every row as it is, and every row it drew here is the same object at
  // the same place: so is this one, with no copy of the chat (bench/transcript-replay.bench.ts god:
  // each thought update copied every row and offset twice).
  const heldOffsets = held.offsets;
  if (!heldOffsets) {
    deliveredInboxCache.set(rows, { rows });
    return rows;
  }
  // The changed rows' drawn rows and offsets first, then one copy of the kept ones with them (keptWith).
  const keep = heldOffsets[reusedRows]!;
  const tail: AcpmuxRow[] = [];
  const tailOffsets: number[] = [];
  at = 0;
  for (let i = reusedRows; i < rows.length; i += 1) {
    tailOffsets.push(keep + tail.length);
    const row = rows[i]!;
    if (relevant(row)) {
      const oldIndex = oldMessages[at++]!.index;
      for (let drawn = heldOffsets[oldIndex]!; drawn < heldOffsets[oldIndex + 1]!; drawn += 1)
        tail.push(held.rows[drawn]!);
    } else tail.push(row);
  }
  tailOffsets.push(keep + tail.length);
  const projected = keptWith(held.rows, keep, tail);
  deliveredInboxCache.set(rows, { rows: projected, offsets: keptWith(heldOffsets, reusedRows, tailOffsets) });
  return projected;
}

function makeBatch(rows: readonly AcpmuxRow[], kind: LaneNoticeKind): AcpmuxRow {
  const first = rows[0]!;
  return {
    id: `lane-notices:${first.id}`,
    version: ++version,
    at: first.at,
    kind: LANE_NOTICE_BATCH,
    text: rows.map((row) => noticeOf(row)?.preview ?? row.text ?? "").join("\n"),
    untyped: true,
    joined: rows.map((row) => row.id),
    laneNoticeBatch: { kind, rows, verdicts: counts(rows), threads: threadList(rows) },
  };
}

function extendBatch(previous: AcpmuxRow, next: AcpmuxRow): AcpmuxRow {
  let byNext = extensionCache.get(previous);
  if (!byNext) {
    byNext = new WeakMap<AcpmuxRow, AcpmuxRow>();
    extensionCache.set(previous, byNext);
  }
  const cached = byNext.get(next);
  if (cached) return cached;
  const current = batchOf(previous);
  const result = current
    ? makeBatch([...current.rows, next], current.kind)
    : makeBatch([previous, next], noticeOf(next)!.kind);
  byNext.set(next, result);
  return result;
}

/// Add a row to a transcript result. A singleton stays a normal row; the second consecutive
/// notice creates the fold, and later notices extend that fold without rescanning the transcript.
export function appendLaneNotice(out: AcpmuxRow[], row: AcpmuxRow): void {
  const notice = noticeOf(row);
  if (!notice || out.length === 0) {
    out.push(row);
    return;
  }
  const previous = out.at(-1)!;
  const previousNotice = noticeOf(previous);
  const previousBatch = batchOf(previous);
  const previousKind = previousBatch?.kind ?? previousNotice?.kind;
  if (previousKind !== notice.kind || phaseOf(previous) !== deliveryPhase(row)) {
    out.push(row);
    return;
  }
  out[out.length - 1] = extendBatch(previous, row);
}

/// Batch after an arrival, not from the per-token render path. An unchanged array gets the exact
/// same result identity, preserving virtualization and avoiding O(rows) work on every token.
export function batchLaneNotices(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  const cached = listCache.get(rows);
  if (cached) return cached;
  const out: AcpmuxRow[] = [];
  for (const row of rows) appendLaneNotice(out, row);
  const result = out.length === rows.length && out.every((row, index) => row === rows[index]) ? rows : out;
  listCache.set(rows, result);
  return result;
}
