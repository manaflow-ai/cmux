// Waiting on you (queue/QueueScreen.tsx): every ask that waits on the person, across agents and
// machines, from acpmux's `_acpmux/review_queue`, highest score first. Approvals, plan approvals,
// questions and pull requests; code changes waiting on review stay the Review queue's job
// (review/), which this page links to. Nothing here is a store of its own: an item leaves as soon
// as acpmux stops reporting it, and an answer goes the way Needs you sends it (needsYou/).
import { questionAnswers, type NeedsYouAnswer, type NeedsYouItem } from "../needsYou/model";
import { questionFromPermission, type AgentQuestion } from "../question/model";
/// How many items one read asks for (acpmux's own default).
export const QUEUE_LIMIT = 200;

export type QueueKind = "approval" | "plan" | "question" | "pr";
export type QueueOption = { optionId: string; name: string; kind?: string };

/// One item of `_acpmux/review_queue` (spec: the wedge's `QueueItem`).
export type QueueItem = {
  id: string;
  kind: QueueKind;
  sessionId: string;
  /// The peer machine that holds the chat; absent for this machine.
  host?: string;
  title: string;
  harness?: string;
  vendor?: string;
  workspaceId?: string;
  ask: string;
  detail?: string;
  /// When it was asked (epoch ms).
  at: number;
  impact: number;
  impactReasons: string[];
  score: number;
  permissionId?: string;
  turnId?: string;
  options: QueueOption[];
  /// The raw permission request of a question, as acpmux recorded it.
  question?: unknown;
  prUrl?: string;
};

/// `total` counts the items acpmux had before its `limit` cut (as many as `items` from an acpmux
/// that does not say).
export type QueueReply = { items: QueueItem[]; peersOmitted: string[]; now: number; total: number };

const KIND_SET: ReadonlySet<string> = new Set<QueueKind>(["approval", "plan", "question", "pr"]);
const OLDER_DAEMON_RE = /method not found|unknown method/i;
const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);
const num = (value: unknown) => (typeof value === "number" && Number.isFinite(value) ? value : undefined);
const record = (value: unknown) =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;

/// The fields a row reads: what it draws, and what it hands to an answer, a verdict or Open. A new
/// `QueueItem` field fails to compile here until it is put in or left out, so a field the server
/// moves on every read (as it does `score`) can never again make every read draw every row.
const ROW_READS: Record<Exclude<keyof QueueItem, "score" | "impact">, true> = {
  id: true,
  kind: true,
  sessionId: true,
  host: true,
  title: true,
  harness: true,
  vendor: true,
  workspaceId: true,
  ask: true,
  detail: true,
  at: true,
  impactReasons: true,
  permissionId: true,
  turnId: true,
  options: true,
  question: true,
  prUrl: true,
};
const ROW_READ_KEYS = Object.keys(ROW_READS) as (keyof typeof ROW_READS)[];

function sameValue(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (!a || !b || typeof a !== "object" || typeof b !== "object") return false;
  if (Array.isArray(a)) {
    if (!Array.isArray(b) || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i += 1) if (!sameValue(a[i], b[i])) return false;
    return true;
  }
  if (Array.isArray(b)) return false;
  const ao = a as Record<string, unknown>;
  const bo = b as Record<string, unknown>;
  let aCount = 0;
  for (const k in ao) {
    if (!Object.hasOwn(ao, k) || ao[k] === undefined) continue;
    aCount += 1;
    if (!Object.hasOwn(bo, k) || !sameValue(ao[k], bo[k])) return false;
  }
  let bCount = 0;
  for (const k in bo) if (Object.hasOwn(bo, k) && bo[k] !== undefined) bCount += 1;
  return aCount === bCount;
}

// Left out: `score`, the sort key acpmux works out from the item's age at each read
// (review_queue.rs `score`), and `impact`, its weight; the read has already sorted by them.
function sameRowReads(a: QueueItem, b: QueueItem): boolean {
  for (let i = 0; i < ROW_READ_KEYS.length; i += 1) {
    const k = ROW_READ_KEYS[i]!;
    if (!sameValue(a[k], b[k])) return false;
  }
  return true;
}

/// A new read's items, each one the previous read's object when nothing its row reads changed, so a
/// read that changes one item draws that row alone (acpmux sends every item on each read).
export function keptItems(previous: readonly QueueItem[], next: readonly QueueItem[]): QueueItem[] {
  const byId = new Map<string, QueueItem>();
  for (let i = 0; i < previous.length; i += 1) byId.set(previous[i]!.id, previous[i]!);
  const out: QueueItem[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const item = next[i]!;
    const old = byId.get(item.id);
    out.push(old && sameRowReads(old, item) ? old : item);
  }
  return out;
}

/// Reads acpmux's answer; an item missing what it needs to be shown is dropped, never drawn half.
export function readQueue(value: unknown, fallbackNow = Date.now()): QueueReply {
  const body = record(value);
  const now = num(body?.now) ?? fallbackNow;
  const items: QueueItem[] = [];
  for (const raw of Array.isArray(body?.items) ? body.items : []) {
    const item = readItem(raw, now);
    if (item) items.push(item);
  }
  const peersOmitted: string[] = [];
  if (Array.isArray(body?.peersOmitted)) {
    for (const peer of body.peersOmitted) {
      const name = text(peer) ?? text(record(peer)?.name);
      if (name) peersOmitted.push(name);
    }
  }
  const total = Math.max(num(body?.total) ?? 0, items.length);
  for (const item of items) {
    if (item.kind === "pr" || item.host) item.id = `${item.id}@${item.host ?? ""}/${item.sessionId}`;
  }
  return { items: sortQueue(items), peersOmitted, now, total };
}

function readItem(raw: unknown, now: number): QueueItem | undefined {
  const item = record(raw);
  const id = text(item?.id);
  const kind = item?.kind as QueueKind;
  const sessionId = text(item?.sessionId);
  if (!item || !id || typeof kind !== "string" || !KIND_SET.has(kind) || (!sessionId && kind !== "pr"))
    return undefined;
  const at = num(item.at) ?? now - (num(item.ageMs) ?? 0);
  const options: QueueOption[] = [];
  if (Array.isArray(item.options)) {
    for (const option of item.options) {
      const value = record(option);
      const optionId = text(value?.optionId);
      if (!optionId) continue;
      const parsed: QueueOption = { optionId, name: text(value?.name) ?? optionId };
      const kindText = text(value?.kind);
      if (kindText) parsed.kind = kindText;
      options.push(parsed);
    }
  }
  const impactReasons: string[] = [];
  if (Array.isArray(item.impactReasons)) {
    for (const reason of item.impactReasons) {
      if (typeof reason === "string" && reason.length > 0) impactReasons.push(reason);
    }
  }
  const out: QueueItem = {
    id,
    kind,
    sessionId: sessionId ?? "",
    title: text(item.title) ?? sessionId ?? id,
    ask: text(item.ask) ?? "",
    at,
    impact: num(item.impact) ?? 0,
    impactReasons,
    score: num(item.score) ?? 0,
    options,
  };
  const host = text(item.host);
  if (host) out.host = host;
  const harness = text(item.harness);
  if (harness) out.harness = harness;
  const vendor = text(item.vendor);
  if (vendor) out.vendor = vendor;
  const workspaceId = text(item.workspaceId);
  if (workspaceId) out.workspaceId = workspaceId;
  const detail = text(item.detail);
  if (detail) out.detail = detail;
  const permissionId = text(item.permissionId);
  if (permissionId) out.permissionId = permissionId;
  const turnId = text(item.turnId);
  if (turnId) out.turnId = turnId;
  const prUrl = text(item.prUrl);
  if (prUrl) out.prUrl = prUrl;
  if (item.question !== undefined && item.question !== null) out.question = item.question;
  return out;
}

/// Highest score first; equal scores, the one asked first; then by id, so the order never shuffles.
export function sortQueue(items: readonly QueueItem[]): QueueItem[] {
  return [...items].sort((a, b) => b.score - a.score || a.at - b.at || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
}

/// What a plain key does on the list (a modified key is the app's). Answers are not plain keys:
/// a permission answer needs the person's click or the app's permission shortcut (Allow Once,
/// Deny), which the host counts as theirs and the page gets as an event (QueueScreen.tsx), never a
/// keystroke the page saw.
export type QueueCommand = { kind: "move"; step: 1 | -1 } | { kind: "open" } | { kind: "export" };

export type QueueKey = { key: string; metaKey?: boolean; ctrlKey?: boolean; altKey?: boolean; shiftKey?: boolean };

export function queueCommand(event: QueueKey): QueueCommand | undefined {
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return undefined;
  switch (event.key) {
    case "j":
    case "ArrowDown":
      return { kind: "move", step: 1 };
    case "k":
    case "ArrowUp":
      return { kind: "move", step: -1 };
    case "Enter":
      return { kind: "open" };
    case "x":
    case "e":
      return { kind: "export" };
    default:
      return undefined;
  }
}

/// The question a `question` item asks, read the way the chat's card reads it.
export function itemQuestion(item: QueueItem): AgentQuestion | undefined {
  if (item.question === undefined || !item.permissionId) return undefined;
  try {
    return questionFromPermission({
      permissionId: item.permissionId,
      session: item.sessionId,
      request: item.question as never,
    });
  } catch {
    return undefined;
  }
}

/// The one-click answers an item takes in place: its exact `allow_once` and `reject_once` options,
/// for an approval or a plan, the tool permissions the host answers for a chat this page does not
/// show (`chat.asks.answer`). Never a lasting grant in their place: an `allow_always` or a
/// `reject_always` is answered in the chat, where the person sees what it keeps deciding, so an
/// item with neither once option shows none here and opens its chat. A pull request takes its
/// verdict instead. A one-pick question takes its choices, which the host sends as its card would
/// (homeInboxModel.ts `replyElsewhere`); a longer one is answered in its chat, where its card shows
/// the whole question. An ask on another machine is answered there.
export function queueAnswers(item: QueueItem): NeedsYouAnswer[] {
  if (item.kind === "pr" || item.host) return [];
  if (item.kind === "question") {
    const question = itemQuestion(item);
    return question ? questionAnswers(question) : [];
  }
  let allow: QueueItem["options"][number] | undefined;
  let deny: QueueItem["options"][number] | undefined;
  for (let i = 0; i < item.options.length; i += 1) {
    const option = item.options[i]!;
    if (allow === undefined && option.kind === "allow_once") allow = option;
    else if (deny === undefined && option.kind === "reject_once") deny = option;
    if (allow !== undefined && deny !== undefined) break;
  }
  const answers: NeedsYouAnswer[] = [];
  if (allow) answers.push({ id: allow.optionId, label: allow.name, tone: "allow" });
  if (deny) answers.push({ id: deny.optionId, label: deny.name, tone: "deny" });
  return answers;
}

/// The item as Needs you's shape, so its answer goes through Needs you's own path
/// (needsYou/useNeedsYou.ts `answerParams` and `answerAnotherChat`), never a copy of it.
export function needsYouItem(item: QueueItem): NeedsYouItem {
  const question = item.kind === "question" ? itemQuestion(item) : undefined;
  const who: NeedsYouItem["who"] = { name: item.title, chief: item.harness === "chief" };
  if (item.harness) who.harness = item.harness;
  const out: NeedsYouItem = {
    id: item.id,
    kind: item.kind === "question" ? "decision" : "approval",
    sessionId: item.sessionId,
    ask: item.ask,
    who,
    at: item.at,
    answers: queueAnswers(item),
  };
  if (item.detail) out.detail = item.detail;
  if (item.permissionId) out.permissionId = item.permissionId;
  if (item.turnId) out.turnId = item.turnId;
  if (question) out.question = question;
  return out;
}

/// Why an item ranks where it does, from acpmux's `impactReasons` (`name` or `name:value`). Only the
/// reasons the page can say in words; an unknown one is left out rather than shown raw.
export type QueueReason =
  | { kind: "blocksTurn" }
  | { kind: "queuedPrompts"; n: number }
  | { kind: "costUsd"; usd: number }
  | { kind: "subsessions"; n: number }
  | { kind: "age" };

export function queueReasons(item: QueueItem): QueueReason[] {
  const out: QueueReason[] = [];
  for (const reason of item.impactReasons) {
    const colon = reason.indexOf(":");
    const name = colon === -1 ? reason : reason.slice(0, colon);
    const n = colon === -1 ? NaN : Number(reason.slice(colon + 1));
    switch (name) {
      case "blocksTurn":
        out.push({ kind: "blocksTurn" });
        break;
      case "queuedPrompts":
        if (Number.isFinite(n) && n > 0) out.push({ kind: "queuedPrompts", n });
        break;
      case "costUsd":
        if (Number.isFinite(n) && n > 0) out.push({ kind: "costUsd", usd: n });
        break;
      case "subsessions":
        if (Number.isFinite(n) && n > 0) out.push({ kind: "subsessions", n });
        break;
      case "age":
        out.push({ kind: "age" });
        break;
    }
  }
  return out;
}

/// The review verdict a pull request item sends (`_acpmux/review_verdict`): acpmux records it
/// on this Mac for the chat that made the PR, so it needs that chat, and another machine's PR has
/// none here (its row opens its chat instead). The wire says `accepted` or `changes`.
export function verdictParams(
  item: QueueItem,
  verdict: "accept" | "changes",
  comment?: string,
): Record<string, unknown> | undefined {
  if (item.kind !== "pr" || !item.prUrl || !item.sessionId || item.host) return undefined;
  const params: Record<string, unknown> = {
    prUrl: item.prUrl,
    sessionId: item.sessionId,
    verdict: verdict === "accept" ? "accepted" : "changes",
  };
  const trimmed = comment?.trim();
  if (trimmed) params.comment = trimmed;
  return params;
}

/// Whether acpmux (or the host relaying to it) does not know the method yet: an older daemon.
export function isOlderDaemon(error: unknown): boolean {
  const code = record(error)?.code;
  if (code === -32601 || code === "-32601" || code === "transport.method_refused") return true;
  const message = error instanceof Error ? error.message : text(record(error)?.message);
  return typeof message === "string" && OLDER_DAEMON_RE.test(message);
}

/// The audit trail's entries, oldest first, page after page (`next` is the cursor of the page
/// after), at most `maxPages` reads: the array `acpmux audit export` prints.
export async function auditEntries(
  read: (params: Record<string, unknown>) => Promise<unknown>,
  maxPages: number,
): Promise<unknown[]> {
  const entries: unknown[] = [];
  // acpmux's cursor is the last entry's `seq`, a number; it goes back exactly as it came.
  let cursor: string | number | undefined;
  for (let page = 0; page < maxPages; page++) {
    const reply = record(await read(cursor === undefined ? {} : { cursor }));
    const list = reply?.entries;
    if (Array.isArray(list)) entries.push(...list);
    const next = reply?.next;
    cursor =
      (typeof next === "string" && next) || (typeof next === "number" && Number.isFinite(next)) ? next : undefined;
    if (cursor === undefined) break;
  }
  return entries;
}
