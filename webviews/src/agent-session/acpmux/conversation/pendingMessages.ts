// Every message other sessions sent this chat that the agent has not read yet is in ONE collapsed
// group at the transcript's end, "N messages from M sessions", never a loose list of rows (Leo,
// 2026-10-29: "And these need to be grouped up... How are there so many
// messages? ... why aren't they folded into the big, like 200-plus messages?").
// Two kinds of message wait, and both go in it:
// - a steer into the running turn the agent has not read yet (`steer === "waiting"`), which the
//   running turn gives up as it is drawn (turns.ts `pending`);
// - a message queued behind the running turn (queuedMessages.ts, kind `QUEUED_MESSAGE`).
// The group has one id while messages wait, so one that arrives after it was drawn joins it, and it
// stays open or closed as the person left it. Each time it comes, after none waited, it is a new
// frame (`frame`), so it enters as news (openBreakpoint.ts `waitsNow`): drawn under its one id as
// known, it popped in whole at a turn's end (agent-pane-turn-end-motion). Opened, its messages are grouped by the session that
// sent them, in the order each session first wrote; each is its own received line (its ⋯ menu kept).
// Once the agent reads a message it leaves the group and draws where it was read.
// The same delivery is shown once by its prompt id (or its row id when the prompt id is absent).
// Preview text is not identity: after a reload the queue may hold only the first 200 characters,
// and distinct messages from the same sender can have identical previews.
//
// Cost: nothing while nothing waits. The group is made once per change of the waiting rows; the
// same rows give the same row back, so the transcript keeps its identity.
import { batchLaneNotices, flattenInboxRows, noticeOf } from "./laneNoticeBatches";
import { keptWith, noteKeptPrefix, notedKeptPrefix, PrefixFilter } from "./prefixFlatMap";
import { isLiveLine, PENDING_MESSAGES, QUEUED_MESSAGE, type AcpmuxRow } from "../model";

/// The group's row id: one while any message waits.
export const PENDING_MESSAGES_ROW_ID = "pending-messages";

/// Whether `row` is another session's message the agent has not read yet in the running turn.
export const isWaitingMessage = (row: AcpmuxRow) =>
  row.kind === "user" &&
  row.steer === "waiting" &&
  (row.incoming?.kind === "message" || row.incoming?.kind === "inbox");

/// A waiting message's prompt id: the queue entry's, or the steer's.
const promptIdOf = (row: AcpmuxRow) => row.queuedMessage?.promptId ?? row.steerPromptId;

/// `rows` with each stable delivery id once. Separate prompt ids remain separate messages,
/// even when their sender, preview and attachments match. Keep row ids in a separate namespace.
export function dedupeMessages(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  if (rows.length < 2) return rows;
  const ids = new Set<string>();
  let out: AcpmuxRow[] | undefined;
  rows.forEach((row, index) => {
    const promptId = promptIdOf(row);
    const id = promptId ? `prompt:${promptId}` : `row:${row.id}`;
    const seen = ids.has(id);
    ids.add(id);
    if (seen) out ??= rows.slice(0, index);
    else out?.push(row);
  });
  return out ?? rows;
}

const waitingReads = new PrefixFilter<AcpmuxRow>((row) => row.kind === QUEUED_MESSAGE || isWaitingMessage(row));

/// Rows Find searches for waiting messages. The transcript draws the same messages through
/// `pendingMessagesRow`, which deduplicates them, so Find must search that same set or it can
/// select a duplicate row id that is not present in the rendered group.

export function searchablePendingRows(
  sourceRows: readonly AcpmuxRow[],
  queuedRows: readonly AcpmuxRow[],
): readonly AcpmuxRow[] {
  const raw = queuedRows.length ? [...sourceRows, ...queuedRows] : sourceRows;
  const all = flattenInboxRows(raw);
  // Read again past the rows a snapshot kept only (prefixFlatMap.ts): Find's rows are made on
  // every snapshot, and a long chat waits on no message most of the time.
  const waiting = waitingReads.read(all).items;
  if (waiting.length === 0) return all;
  const kept = new Set(dedupeMessages(waiting));
  const visible = flattenInboxRows([...kept]);
  return all
    .filter(
      (row) =>
        (row.kind !== QUEUED_MESSAGE && !isWaitingMessage(row)) || (kept.has(row) && noticeOf(row)?.kind !== "inbox"),
    )
    .concat(visible.filter((row) => !kept.has(row)));
}

/// The key a message's sender is grouped under: its chat here, else what its chat is asked for by
/// (a relayed sender's `MACHINE/SESSION`), else its name. Two machines' chats can share a name.
export const senderKey = (row: AcpmuxRow) =>
  row.incoming?.kind === "message"
    ? (row.incoming.message.sessionId ?? row.incoming.message.lookup ?? row.incoming.message.name)
    : row.id;

/// The group's messages by sender, each sender once in the order it first wrote, its messages oldest first.
export function bySender(rows: readonly AcpmuxRow[]): { key: string; rows: AcpmuxRow[] }[] {
  const groups = new Map<string, AcpmuxRow[]>();
  for (const row of rows) {
    const key = senderKey(row);
    const list = groups.get(key);
    if (list) list.push(row);
    else groups.set(key, [row]);
  }
  const out: { key: string; rows: AcpmuxRow[] }[] = [];
  for (const [key, list] of groups) out.push({ key, rows: list });
  return out;
}

/// `rows`, then what waits at the transcript's end (`waiting`: the group of waiting messages, a
/// guest's held prompt), with a running turn's live line kept the last row: the shimmer stays at
/// the bottom, under what waits, as a held prompt already sits over it in its turn (Leo, 2026-11-03:
/// "thinking shimmer not being at the bottom looks bad").
const WAITING_HISTORY = 4;
type WaitingRunEntry = { rows: WeakRef<AcpmuxRow[]>; out: WeakRef<AcpmuxRow[]>; keepLimit: number };
const lastWaitingRuns: WaitingRunEntry[] = [];

export function withWaitingRows(rows: AcpmuxRow[], waiting: readonly AcpmuxRow[]): AcpmuxRow[] {
  if (waiting.length === 0) return rows;
  const last = rows.at(-1);
  const hasLiveTail = Boolean(last && isLiveLine(last));
  const prefixLen = hasLiveTail ? rows.length - 1 : rows.length;
  const out = keptWith(rows, prefixLen, hasLiveTail ? [...waiting, last!] : waiting);
  let matched = false;
  let hasDead = false;
  for (let i = lastWaitingRuns.length - 1; i >= 0; i -= 1) {
    const entry = lastWaitingRuns[i]!;
    const prevRows = entry.rows.deref();
    const prevOut = entry.out.deref();
    if (!prevRows || !prevOut) {
      hasDead = true;
      continue;
    }
    if (!matched) {
      const common = notedKeptPrefix(prevRows, rows);
      if (common > 0) {
        const kept = Math.min(common, entry.keepLimit, prefixLen);
        if (kept > 0) noteKeptPrefix(out, prevOut, kept, true);
        matched = true;
      }
    }
  }
  // Compact surviving entries in place before deciding whether to evict the oldest live entry.
  if (hasDead) {
    let write = 0;
    for (let i = 0; i < lastWaitingRuns.length; i += 1) {
      const entry = lastWaitingRuns[i]!;
      if (entry.rows.deref() && entry.out.deref()) {
        if (write !== i) lastWaitingRuns[write] = entry;
        write += 1;
      }
    }
    lastWaitingRuns.length = write;
  }
  const nextEntry: WaitingRunEntry = { rows: new WeakRef(rows), out: new WeakRef(out), keepLimit: prefixLen };
  if (lastWaitingRuns.length >= WAITING_HISTORY) {
    for (let i = 1; i < lastWaitingRuns.length; i += 1) {
      lastWaitingRuns[i - 1] = lastWaitingRuns[i]!;
    }
    lastWaitingRuns[lastWaitingRuns.length - 1] = nextEntry;
  } else {
    lastWaitingRuns.push(nextEntry);
  }
  return out;
}

let version = 0;
/// Counts the group's comings, each its own frame.
let comings = 0;

/// The one group row of the waiting messages (`steers`, then `queued`), or undefined when none wait.
/// `last`: the previous result, given back while it holds the same rows.
export function pendingMessagesRow(
  steers: readonly AcpmuxRow[],
  queued: readonly AcpmuxRow[],
  last?: AcpmuxRow,
): AcpmuxRow | undefined {
  const eligible: AcpmuxRow[] = [];
  for (let i = 0; i < steers.length; i += 1) {
    const row = steers[i]!;
    if (row.kind === QUEUED_MESSAGE || isWaitingMessage(row)) eligible.push(row);
  }
  for (let i = 0; i < queued.length; i += 1) {
    const row = queued[i]!;
    if (row.kind === QUEUED_MESSAGE || isWaitingMessage(row)) eligible.push(row);
  }
  if (eligible.length === 0) return undefined;
  const members = dedupeMessages(eligible);
  if (members.length === 0) return undefined;
  const held = last?.pendingMessages?.rows;
  if (held && held.length === members.length && held.every((row, index) => row === members[index])) return last;
  const flat = members.some((row) => row.inboxDelivery === true || noticeOf(row)?.kind === "inbox");
  const flattened = flattenInboxRows(members);
  // Inbox deliveries already form the flat message run required by the waiting card. Keep
  // report batching out of that run so no notice/report group can nest inside the outer card.
  const displayRows = flat ? flattened : batchLaneNotices(flattened);
  return {
    id: PENDING_MESSAGES_ROW_ID,
    // The frame of this coming, kept while messages wait (`last`); none waited before: a new one.
    frame: last?.frame ?? `${PENDING_MESSAGES_ROW_ID}@${++comings}`,
    version: ++version,
    at: members[0]!.at,
    kind: PENDING_MESSAGES,
    // Find counts the messages' words; the group opens for a match in one of them.
    text: displayRows
      .map((row) => (row.incoming?.kind === "message" ? row.incoming.message.text : (row.text ?? "")))
      .join("\n\n"),
    untyped: true,
    joined: [...members.map((row) => row.id), ...displayRows.map((row) => row.id)],
    pendingMessages: { rows: members, displayRows, ...(flat ? { flat: true } : {}) },
  };
}
