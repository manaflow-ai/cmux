// acpmux's inbox notice (hub/inbox.rs `render`, provenance kind `inbox_notice`): the one prompt
// that tells the agent other agents wrote it, with a line per thread. Its text is written for the
// agent; the transcript draws its threads instead, each as another agent's received line (its
// sender, the thread's label, the newest message's first line, "+N more"), never the person's
// bubble and never the instruction text (Leo, 2026-10-31, on three such bubbles in a row: "isn't
// this rendered pretty terribly? why do we have this like this? why is there so much additional
// text?"). The provenance's `threads` name each thread; a notice logged before they carried a label
// and a preview has them read back from its text. Notices next to each other draw as one group
// (`mergeInboxNotices`), a thread named in two of them once.
import type { AcpmuxRow } from "../model";
import { keptPrefix, noteKeptPrefix } from "./prefixFlatMap";
import { withoutRelayEnvelope, withoutRelayHead } from "./relayEnvelope";
import { bareSender, relayAddress, senderRecord, senderUnverified, type SenderRecord } from "./senderIdentity";
import type { SentFrom } from "./sentFromHarness";

/// Who sent a message, as acpmux records it (`sender`, prompt_provenance.rs
/// `sender_record_with_auth`): the sending chat's id when acpmux proved it, and the name it gave
/// (its label, never cut). A chip opens the sender by these, never by `from`, the line's display
/// text (Leo, 2026-11-07: clicking a sender "just fundamentally doesn't load"). The record's
/// verification and harness read as `unverified` and `harness` beside it.
export type SenderRef = { session?: string; label?: string };

/// One message of a thread, as the notice or `_acpmux/inbox_thread` gives it. `from` is the bare
/// name (senderIdentity.ts); `unverified` when acpmux could not verify who sent it, `harness` the
/// sender's family from its record.
export type InboxMessage = {
  promptId?: string;
  from: string;
  sender?: SenderRef;
  at?: number;
  text: string;
  unverified?: true;
  harness?: string;
};

/// One thread of a notice.
export type InboxThread = {
  /// acpmux's thread id: `pr:N`, `topic:T`, `from:SENDER/pr:N` or `from:SENDER`.
  threadId: string;
  /// How it reads: `#N`, the topic, or empty for a sender's own thread.
  label: string;
  /// Its senders, the first first.
  from: string[];
  /// The newest message's sender's session, when it is a chat here.
  fromSession?: string;
  /// The newest message's sender, as acpmux recorded it (its label and session).
  sender?: SenderRef;
  /// The newest message's sender's harness family (`claude`, `codex`, ...), when acpmux bound it
  /// (prompt_provenance.rs `fromHarness`; cmux#30247) or its sender record names it: its line draws
  /// that harness's mark.
  fromHarness?: string;
  /// acpmux could not verify the newest message's sender (its record's `verification`, or an older
  /// acpmux's suffix on its name): the line's subtle marker, never words in the name.
  unverified?: true;
  /// The new messages the notice brought.
  count: number;
  /// The newest one's first line.
  preview: string;
  /// The newest one whole, when the notice held no messages but acpmux sent it under its bound
  /// (hub/inbox.rs `newest`): the line draws it at once, with no read that grows it.
  newest?: string;
  /// It holds a block or a question.
  blocker: boolean;
  /// The new messages' prompt ids: an opened thread shows these.
  promptIds: string[];
  /// The messages whole, oldest first, when the notice holds them.
  messages?: InboxMessage[];
  /// Where each message says it came from, by its prompt id (`sender_claim`, sentFromHarness.ts):
  /// a sender chip under it.
  sentFrom?: Record<string, SentFrom>;
  /// The tool's notice its newest message is, as acpmux read it (hub/inbox.rs `notice`,
  /// notice_read.rs): the line names its detector, not the relay host, draws its severity and
  /// title, and counts the repeats of its condition (Leo, 2026-11-25: "how can we improve this?").
  notice?: ThreadNotice;
};

/// A thread's newest notice: its detector, severity and title, its host, and how many of the
/// thread's messages report the same condition and the newest one's time.
export type ThreadNotice = {
  sender: string;
  severity: "fire" | "warn" | "info";
  title: string;
  host?: string;
  repeats: number;
  lastAt?: number;
};

const SEVERITIES = new Set(["fire", "warn", "info"]);

/// acpmux's `notice` part, or undefined when it names no sender and title.
export function threadNotice(value: unknown): ThreadNotice | undefined {
  if (!value || typeof value !== "object") return undefined;
  const n = value as Record<string, unknown>;
  const sender = text(n.sender).trim();
  const title = text(n.title).trim();
  if (!sender || !title) return undefined;
  const severity = SEVERITIES.has(text(n.severity)) ? (text(n.severity) as ThreadNotice["severity"]) : "info";
  const repeats = typeof n.repeats === "number" && n.repeats > 1 ? Math.floor(n.repeats) : 1;
  return {
    sender,
    severity,
    title,
    ...(text(n.host) && { host: text(n.host) }),
    repeats,
    ...(typeof n.lastAt === "number" && { lastAt: n.lastAt }),
  };
}

export type InboxNotice = { threads: InboxThread[] };

/// The id a thread's line keeps its open state under (incomingOpened.ts): the notice row's and the
/// thread's.
export const inboxThreadKey = (rowId: string, threadId: string) => `${rowId}\u0000${threadId}`;

const text = (value: unknown): string => (typeof value === "string" ? value : "");
/// The session and lookup label of acpmux's sender record (senderIdentity.ts `senderRecord`): a
/// relayed sender's label is its relay address (senderIdentity.ts `relayAddress`), since the
/// record's label is then only the name the sender declared (`--from`), which a local namesake may
/// hold too (cmux#38642 review).
const senderRef = (record: SenderRecord | undefined): SenderRef | undefined => {
  if (!record) return undefined;
  const label = relayAddress(record.relay) ?? record.label;
  return record.session || label
    ? { ...(record.session && { session: record.session }), ...(label && { label }) }
    : undefined;
};

/// The key a sender's chat is asked for by: its session id, else the name it gave, else `from`.
export const senderKey = (from: string, sender: SenderRef | undefined): string =>
  sender?.session ?? sender?.label ?? from.trim();

const strings = (value: unknown): string[] =>
  Array.isArray(value) ? value.filter((v): v is string => typeof v === "string" && v.trim() !== "") : [];

/// How a thread id reads (hub/inbox.rs `label`): `#N` for a pull request, the topic, else nothing.
export function threadLabel(threadId: string): string {
  if (threadId.startsWith("pr:")) return `#${threadId.slice(3)}`;
  if (threadId.startsWith("topic:")) return threadId.slice(6);
  const pr = /\/pr:(\d+)$/.exec(threadId);
  return pr ? `#${pr[1]}` : "";
}

/// The daemon's label without the quotes it puts around a topic for the agent, nor the unverified
/// suffix an older acpmux put on a self-named sender's thread.
const shownLabel = (written: string, threadId: string): string => {
  const label = bareSender(written).name;
  const quoted = /^"([\s\S]*)"$/.exec(label);
  if (quoted) return quoted[1]!;
  return label === "messages" ? "" : label || threadLabel(threadId);
};

/// A thread's line in the notice's text: `- [blocker] N new in LABEL from A, B: PREVIEW (thread KEY)`,
/// its preview, from a notice logged before the provenance carried one.
function previewFromText(notice: string, threadId: string): string {
  const end = ` (thread ${threadId})`;
  if (!notice.includes(end)) return "";
  const len = notice.length;
  const minLen = 2 + end.length;
  let start = 0;
  while (start <= len) {
    const nl = notice.indexOf("\n", start);
    const lineEnd = nl === -1 ? len : nl;
    if (lineEnd - start >= minLen && notice.startsWith("- ", start) && notice.startsWith(end, lineEnd - end.length)) {
      const bodyStart = start + 2;
      const bodyEnd = lineEnd - end.length;
      const colon = notice.indexOf(": ", bodyStart);
      if (colon < 0 || colon + 2 > bodyEnd) return "";
      return notice.slice(colon + 2, bodyEnd).trim();
    }
    if (nl === -1) break;
    start = nl + 1;
  }
  return "";
}

/// The notice a prompt is, from its provenance (`threads`) and its text, or undefined when it names
/// no thread.
type NoticeLineIndex = {
  previews: Map<string, string>;
  blockerThreads: Set<string>;
  blockerLines: string[];
};

function indexNoticeLines(notice: string): NoticeLineIndex {
  const previews = new Map<string, string>();
  const blockerThreads = new Set<string>();
  const blockerLines: string[] = [];
  if (!notice.includes("- ")) return { previews, blockerThreads, blockerLines };
  const len = notice.length;
  let start = 0;
  while (start <= len) {
    const nl = notice.indexOf("\n", start);
    const lineEnd = nl === -1 ? len : nl;
    if (lineEnd - start >= 2 && notice.startsWith("- ", start)) {
      const isBlocker = lineEnd - start >= 12 && notice.startsWith("- [blocker] ", start);
      if (isBlocker) blockerLines.push(notice.slice(start, lineEnd));
      if (lineEnd > start + 12 && notice.charCodeAt(lineEnd - 1) === 41) {
        const tag = notice.lastIndexOf(" (thread ", lineEnd - 1);
        if (tag >= start + 2) {
          const id = notice.slice(tag + 9, lineEnd - 1);
          if (isBlocker) blockerThreads.add(id);
          if (!previews.has(id)) {
            const colon = notice.indexOf(": ", start + 2);
            previews.set(id, colon >= 0 && colon + 2 <= tag ? notice.slice(colon + 2, tag).trim() : "");
          }
        }
      }
    }
    if (nl === -1) break;
    start = nl + 1;
  }
  return { previews, blockerThreads, blockerLines };
}

export function inboxNotice(notice: string, provenance: Record<string, unknown>): InboxNotice | undefined {
  if (!Array.isArray(provenance.threads)) return undefined;
  const threads: InboxThread[] = [];
  let lineIndex: NoticeLineIndex | undefined;
  const getLineIndex = (): NoticeLineIndex => (lineIndex ??= indexNoticeLines(notice));
  for (const part of provenance.threads) {
    if (!part || typeof part !== "object") continue;
    const p = part as Record<string, unknown>;
    const threadId = text(p.threadId);
    if (!threadId) continue;
    const promptIds = strings(p.promptIds);
    const count = typeof p.new === "number" && p.new > 0 ? p.new : Math.max(1, promptIds.length);
    const held = Array.isArray(p.messages) ? inboxMessages(p.messages) : undefined;
    const newest = held?.at(-1)?.text;
    const rawFrom = strings(p.from);
    const senders = rawFrom.length > 0 ? rawFrom.map(bareSender) : [];
    const record = senderRecord(p.sender);
    const sender = senderRef(record);
    const lastHeld = held && held.length > 0 ? held[held.length - 1] : undefined;
    const harness = text(p.fromHarness) || record?.harness || lastHeld?.harness;
    const unverified =
      senderUnverified(record, senders.length > 0 ? senders[senders.length - 1]!.declared : false) ||
      lastHeld?.unverified === true;
    // The thread's flag is its newest sender's (its record, or an older acpmux's suffix on its
    // `from`), which acpmux may say only on the thread: that message is marked too, so its row and
    // the group's hover show it (laneNoticeBatches.ts, MessageGroupHover.tsx).
    const toolNotice = threadNotice(p.notice);
    let messages = held;
    if (unverified && held && lastHeld && !lastHeld.unverified) {
      messages = held.slice();
      messages[messages.length - 1] = { ...lastHeld, unverified: true as const };
    }
    let preview = withoutRelayHead(text(p.preview).trim());
    if (!preview) {
      const fromText = !threadId.includes(" (thread ")
        ? (getLineIndex().previews.get(threadId) ?? "")
        : previewFromText(notice, threadId);
      preview = withoutRelayHead(fromText) || firstLine(newest ?? "");
    }
    let blocker = p.blocker === true;
    if (!blocker) {
      const idx = getLineIndex();
      if (idx.blockerLines.length > 0) {
        if (idx.blockerThreads.has(threadId)) {
          blocker = true;
        } else {
          const tag = `(thread ${threadId})`;
          for (let b = 0; b < idx.blockerLines.length; b += 1) {
            if (idx.blockerLines[b]!.includes(tag)) {
              blocker = true;
              break;
            }
          }
        }
      }
    }
    threads.push({
      threadId,
      label: shownLabel(text(p.label), threadId),
      from: (() => {
        const names: string[] = [];
        const seenNames = new Set<string>();
        for (let s = 0; s < senders.length; s += 1) {
          const senderName = senders[s]!.name;
          if (senderName && !seenNames.has(senderName)) {
            seenNames.add(senderName);
            names.push(senderName);
          }
        }
        return names;
      })(),
      ...(text(p.fromSession) && { fromSession: text(p.fromSession) }),
      ...(sender && { sender }),
      ...(harness && { fromHarness: harness }),
      ...(unverified && { unverified: true as const }),
      count,
      preview,
      blocker,
      promptIds,
      ...(messages?.length && { messages }),
      ...(!messages?.length && typeof p.newest === "string" && { newest: withoutRelayEnvelope(p.newest) }),
      ...(toolNotice && { notice: toolNotice }),
    });
  }
  return threads.length ? { threads } : undefined;
}

/// A thread's messages as acpmux records them (a notice's `messages`, `_acpmux/inbox_thread`), each
/// without the broker label it came in (relayEnvelope.ts): every one is another agent's. An opened
/// thread's sender is its `fromName`, the name alone; its `from` is the agent's words for it.
export function inboxMessages(records: unknown[]): InboxMessage[] {
  const out: InboxMessage[] = [];
  for (let i = 0; i < records.length; i += 1) {
    const r = records[i] as Record<string, unknown> | null;
    if (!r || typeof r.text !== "string") continue;
    const name = bareSender(text(r.from));
    const record = senderRecord(r.sender);
    const sender = senderRef(record);
    out.push({
      from: text(r.fromName) || name.name,
      ...(sender && { sender }),
      text: withoutRelayEnvelope(r.text),
      ...(senderUnverified(record, name.declared) && { unverified: true as const }),
      ...(record?.harness && { harness: record.harness }),
      ...(typeof r.promptId === "string" && { promptId: r.promptId }),
      ...(typeof r.at === "number" && { at: r.at }),
    });
  }
  return out;
}

function firstLine(value: string): string {
  const len = value.length;
  let start = 0;
  while (start <= len) {
    const nl = value.indexOf("\n", start);
    const lineEnd = nl === -1 ? len : nl;
    const trimmed = value.slice(start, lineEnd).trim();
    if (trimmed) return trimmed;
    if (nl === -1) break;
    start = nl + 1;
  }
  return "";
}

/// Every message the notice's threads hold, for Find, else their newest messages or previews.
export function inboxText(notice: InboxNotice): string {
  const parts: string[] = [];
  for (let i = 0; i < notice.threads.length; i += 1) {
    const thread = notice.threads[i]!;
    if (thread.messages) {
      let chunk = "";
      for (let j = 0; j < thread.messages.length; j += 1) {
        if (j > 0) chunk += "\n\n";
        chunk += thread.messages[j]!.text;
      }
      parts.push(chunk);
    } else {
      parts.push(thread.newest ?? thread.preview);
    }
  }
  return parts.join("\n\n");
}

/// The notice's messages and senders: "N messages", and every sender once.
export function inboxCounts(notice: InboxNotice): { messages: number; senders: string[] } {
  const seen = new Set<string>();
  const senders: string[] = [];
  let messages = 0;
  for (let i = 0; i < notice.threads.length; i += 1) {
    const thread = notice.threads[i]!;
    messages += thread.count;
    for (let j = 0; j < thread.from.length; j += 1) {
      const from = thread.from[j]!;
      if (!seen.has(from)) {
        seen.add(from);
        senders.push(from);
      }
    }
  }
  return { messages, senders };
}

/// A thread's newest sender: its newest message's, else its last named.
const newestFrom = (thread: InboxThread): string => thread.messages?.at(-1)?.from ?? thread.from.at(-1) ?? "";

/// A thread's sender as acpmux identified it: its session id, else its record's label, from the
/// thread's record, else its newest message's own (acpmux may name it only there).
const senderIdentity = (thread: InboxThread) => {
  const record = thread.sender ?? thread.messages?.at(-1)?.sender;
  return { session: record?.session || thread.fromSession, label: record?.label };
};

/// Whether the later thread's newest sender is the earlier one's own chat, not only its name: the
/// later one names no identity of its own, or both name the same session (else, when neither names
/// one, the same record). Two chats can share a name or a label (cmux#38642, cmux#38791 reviews), so
/// a matching one alone never lends one's record, session, family or unverified mark to the other.
const sameSender = (held: InboxThread, next: InboxThread): boolean => {
  if (newestFrom(held) !== newestFrom(next)) return false;
  const a = senderIdentity(held);
  const b = senderIdentity(next);
  if (!b.session && !b.label) return true;
  if (a.session || b.session) return a.session === b.session;
  return !!a.label && a.label === b.label;
};

/// Two notices as one: a thread in both once, with the later one's newest message.
export function joinNotices(first: InboxNotice, later: InboxNotice): InboxNotice {
  const threads: InboxThread[] = [];
  const indexById = new Map<string, number>();
  for (let i = 0; i < first.threads.length; i += 1) {
    const thread = { ...first.threads[i]! };
    if (!indexById.has(thread.threadId)) indexById.set(thread.threadId, i);
    threads.push(thread);
  }
  for (let i = 0; i < later.threads.length; i += 1) {
    const next = later.threads[i]!;
    const at = indexById.get(next.threadId);
    if (at === undefined) {
      indexById.set(next.threadId, threads.length);
      threads.push(next);
      continue;
    }
    const held = threads[at]!;
    const mergedFrom = [...held.from];
    if (next.from.length > 0) {
      const heldSet = held.from.length > 4 ? new Set(held.from) : undefined;
      for (let j = 0; j < next.from.length; j += 1) {
        const name = next.from[j]!;
        if (!(heldSet ? heldSet.has(name) : held.from.includes(name))) {
          mergedFrom.push(name);
        }
      }
    }
    const joined: InboxThread = {
      ...next,
      label: next.label || held.label,
      from: mergedFrom,
      count: held.count + next.count,
      blocker: held.blocker || next.blocker,
      promptIds: [...held.promptIds, ...next.promptIds],
    };
    // The later notice names the newest sender; when it is the earlier one's own chat and says less
    // of it, the earlier one's record, session, family and unverified mark still hold. A record of
    // its own (the thread's, or its newest message's) says whether that sender is verified, so the
    // earlier mark never reaches a newest message its own notice did not mark (cmux#38642 review).
    if (sameSender(held, next)) {
      if (!next.sender && held.sender) joined.sender = held.sender;
      if (!next.fromSession && held.fromSession) joined.fromSession = held.fromSession;
      if (!next.fromHarness && held.fromHarness) joined.fromHarness = held.fromHarness;
      const ownRecord = next.sender ?? next.messages?.at(-1)?.sender;
      if (!next.unverified && held.unverified && !ownRecord) joined.unverified = held.unverified;
    }
    if (held.sentFrom || next.sentFrom) joined.sentFrom = { ...held.sentFrom, ...next.sentFrom };
    // Whole only when both notices held their messages whole.
    delete joined.messages;
    if (held.messages && next.messages) joined.messages = [...held.messages, ...next.messages];
    threads[at] = joined;
  }
  return { threads };
}

const isNotice = (row: AcpmuxRow) => row.kind === "user" && row.incoming?.kind === "inbox";

/// `rows` with each run of notices next to each other (rows that draw nothing between them) as the
/// first one's row, holding every thread of the run (`joined` names the rest, for Find). The same
/// rows give the same array back; a run gives the same merged row back while its rows hold.
/// Rows change at their tail, so a call reads again only the rows after the last run that closed
/// before the first row that changed (`keptPrefix`): a tool call arriving in a long chat costs its
/// own rows, not a read of every row's kind (bench/transcript-replay.bench.ts, god log).
export function mergeInboxNotices(rows: AcpmuxRow[]): AcpmuxRow[] {
  const last = lastMerge?.rows.deref();
  const lastOut = lastMerge?.out.deref();
  let start = 0;
  let out: AcpmuxRow[] | undefined;
  let swallowed: number[] = [];
  if (last && lastOut && lastMerge) {
    if (last === rows) return lastOut;
    // Back from the first changed row to one that ends any run (neither a notice nor a row that
    // draws nothing): no run crosses it, so what came before it merged as it did last time.
    start = keptPrefix(last, rows);
    while (start > 0 && (isNotice(rows[start - 1]!) || rows[start - 1]!.incoming?.kind === "hidden")) start -= 1;
    // The rows each earlier run took in (the source index after the run, and how many rows the
    // merge has dropped by then) say where the kept rows' items end in the last output.
    const prevSwallowed = lastMerge.swallowed;
    let keepCount = 0;
    while (keepCount < prevSwallowed.length && prevSwallowed[keepCount]! <= start) keepCount += 1;
    if (keepCount > 0) {
      swallowed = prevSwallowed.slice(0, keepCount);
      const left = lastMerge.dropped[keepCount - 1]!;
      if (left > 0) out = lastOut.slice(0, start - left);
    }
  }
  const kept = swallowed.length;
  const dropped: number[] = kept > 0 && lastMerge && last ? lastMerge.dropped.slice(0, kept) : [];
  for (let index = start; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (!isNotice(row)) {
      out?.push(row);
      continue;
    }
    const run = [row];
    let next = index + 1;
    for (let at = next; at < rows.length; at += 1) {
      const candidate = rows[at]!;
      if (isNotice(candidate)) {
        run.push(candidate);
        next = at + 1;
      } else if (candidate.incoming?.kind !== "hidden") break;
    }
    if (run.length === 1) {
      out?.push(row);
      continue;
    }
    out ??= rows.slice(0, index);
    out.push(mergedRow(run));
    swallowed.push(next);
    dropped.push((dropped.at(-1) ?? 0) + next - index - 1);
    // The rows that draw nothing inside the run go with it; any after it stay.
    index = next - 1;
  }
  const result = out ?? rows;
  if (out && lastOut) noteKeptPrefix(out, lastOut, start - (dropped[kept - 1] ?? 0));
  lastMerge = { rows: new WeakRef(rows), out: new WeakRef(result), swallowed, dropped };
  return result;
}

/// The last call's rows and output, held weakly (a closed chat leaves nothing here), with each run
/// it merged: `swallowed[i]` the index after the run, `dropped[i]` how many rows the merge had left
/// out by then.
let lastMerge:
  | { rows: WeakRef<AcpmuxRow[]>; out: WeakRef<AcpmuxRow[]>; swallowed: number[]; dropped: number[] }
  | undefined;

/// The merged row drawn for a run, by the run's first row object: reused while the run holds the
/// very same row objects, so it never stands in for another chat's rows that share ids.
const merged = new WeakMap<AcpmuxRow, { run: readonly AcpmuxRow[]; row: AcpmuxRow }>();

/// One row for a run of notices, the one drawn before when the run is the same rows.
function mergedRow(run: AcpmuxRow[]): AcpmuxRow {
  const first = run[0]!;
  const held = merged.get(first);
  if (held && held.run.length === run.length) {
    let same = true;
    for (let i = 0; i < run.length; i += 1) {
      if (held.run[i] !== run[i]) {
        same = false;
        break;
      }
    }
    if (same) return held.row;
  }
  const joined: string[] = [];
  let version = first.version;
  let notice = (first.incoming as { kind: "inbox"; notice: InboxNotice }).notice;
  for (let i = 1; i < run.length; i += 1) {
    const member = run[i]!;
    joined.push(member.id);
    version += member.version;
    notice = joinNotices(notice, (member.incoming as { notice: InboxNotice }).notice);
  }
  const row = { ...first, version, joined, text: inboxText(notice), incoming: { kind: "inbox" as const, notice } };
  merged.set(first, { run, row });
  return row;
}
