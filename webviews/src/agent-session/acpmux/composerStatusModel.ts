// What acpmux says of a chat's status (the composer status dot that drew it was removed, Leo 2026-11-30). acpmux decides the
// session's items and facts (`summary.composerStatus`, cmux-tui/crates/acpmux/src/protocol/
// composer_status.rs) and the machine link's item (`status` on a peer's link); the pane adds only what
// it alone knows (its own connection to acpmux, a send it holds). Everything here is pure: the dot's
// clock is passed in, so a test runs it on a fake one.
import { hostRecoveryLine, type HostRestoring } from "./hostRetry";
import { CONNECTION_QUIET_MS } from "../../ui/lasting";
import type { StringKey } from "./i18n";
import type { FactKind, StatusAction, StatusKind, StatusLevel } from "./protocol/generated/types";

export type { FactKind, StatusAction, StatusKind, StatusLevel };

/// One entry of the dot's rundown (acpmux `StatusItem`), with every optional field absent, never null.
export type StatusItem = {
  kind: StatusKind;
  level: StatusLevel;
  /// A string-catalog key; one this build does not know is never drawn (`statusWordsKey`).
  words: string;
  subject?: string;
  since?: number;
  until?: number;
  /// The dot shows it no earlier than this, ms since the epoch.
  showAt?: number;
  action?: StatusAction;
};

/// One piece of the footer's quiet metadata (acpmux `FooterFact`).
export type FooterFact = {
  kind: FactKind;
  text?: string;
  count?: number;
  /// The share of the context window used, 0 to 1.
  fraction?: number;
  since?: number;
  /// Worth a counter in the footer row itself now.
  live: boolean;
  /// Worth its words in the footer at rest (the machine of a chat on another machine); the pane
  /// draws it only behind `composer-machine-at-rest`.
  atRest?: boolean;
};

export type ComposerStatus = { items: StatusItem[]; facts: FooterFact[] };

const KINDS: ReadonlySet<string> = new Set<StatusKind>([
  "machineLink",
  "rateLimited",
  "stuck",
  "queuePaused",
  "harnessSandbox",
  "agentService",
  "restoringSessions",
  "sendsHeld",
]);
const LEVELS: ReadonlySet<string> = new Set<StatusLevel>(["info", "attention", "problem"]);
const ACTIONS: ReadonlySet<string> = new Set<StatusAction>(["reconnect", "resumeQueue", "signIn", "update"]);
const FACTS: ReadonlySet<string> = new Set<FactKind>([
  "machine",
  "folder",
  "branch",
  "harness",
  "model",
  "context",
  "turn",
  "subagents",
  "queued",
]);

/// Every words key this build draws. A key acpmux sends that is not here (a newer daemon's) renders
/// nothing rather than the raw key.
const WORDS: Record<string, StringKey> = {
  "status.machineLink.connecting": "status.machineLink.connecting",
  "status.machineLink.reconnecting": "status.machineLink.reconnecting",
  "status.machineLink.degraded": "status.machineLink.degraded",
  "status.machineLink.restarting": "status.machineLink.restarting",
  "status.machineLink.offline": "status.machineLink.offline",
  "status.machineLink.removed": "status.machineLink.removed",
  "status.machineLink.authFailed": "status.machineLink.authFailed",
  "status.machineLink.updateRequired": "status.machineLink.updateRequired",
  "status.machineLink.offline.credentialUnavailable": "status.machineLink.offline.credentialUnavailable",
  "status.machineLink.offline.machineStopped": "status.machineLink.offline.machineStopped",
  "status.machineLink.offline.loginNeeded": "status.machineLink.offline.loginNeeded",
  "status.machineLink.offline.restartBudgetExceeded": "status.machineLink.offline.restartBudgetExceeded",
  "status.machineLink.offline.diskFull": "status.machineLink.offline.diskFull",
  "status.rateLimited.parked": "status.rateLimited.parked",
  "status.rateLimited.until": "status.rateLimited.until",
  "status.stuck.harnessUnavailable": "status.stuck.harnessUnavailable",
  "status.stuck.capacity": "status.stuck.capacity",
  "status.stuck.auth": "status.stuck.auth",
  "status.stuck.spawnFailed": "status.stuck.spawnFailed",
  "status.harnessSandbox.failing": "status.harnessSandbox.failing",
  "status.queuePaused.paused": "status.queuePaused.paused",
  "status.queuePaused.why": "status.queuePaused.why",
  "status.agentService.reconnecting": "status.agentService.reconnecting",
  "status.restoringSessions.restoring": "status.restoringSessions.restoring",
  "status.sendsHeld.held": "status.sendsHeld.held",
};

/// The words key a machine's concrete offline reason draws, for the chat-unavailable state's title
/// (ChatUnavailableState): the dot's words stay named here, in the dot's own files (RFD 0128).
export function offlineWhyWordsKey(
  why:
    | "authFailed"
    | "updateRequired"
    | "credentialUnavailable"
    | "machineStopped"
    | "loginNeeded"
    | "restartBudgetExceeded"
    | "diskFull",
): StringKey {
  switch (why) {
    case "authFailed":
      return "status.machineLink.authFailed";
    case "updateRequired":
      return "status.machineLink.updateRequired";
    case "credentialUnavailable":
      return "status.machineLink.offline.credentialUnavailable";
    case "machineStopped":
      return "status.machineLink.offline.machineStopped";
    case "loginNeeded":
      return "status.machineLink.offline.loginNeeded";
    case "restartBudgetExceeded":
      return "status.machineLink.offline.restartBudgetExceeded";
    case "diskFull":
      return "status.machineLink.offline.diskFull";
  }
}

/// The words key a running turn's live line draws while the pane is not live-attached to its
/// machine (conversation/reconnectingLine.ts): the dot's words stay named here, in the dot's own
/// files (RFD 0128).
export function reconnectingWordsKey(named: boolean): StringKey {
  return named ? "status.machineLink.reconnecting" : "status.agentService.reconnecting";
}

/// A link coming back on its own: silent, from the dot as from the machine row (Leo, 2026-11-24:
/// "let's just keep optimistically connecting and reinforcing the connection"). acpmux sends none of
/// these now (composer_status.rs `machine_link_item`); an older one still may. A pattern over the
/// words acpmux sends, not copy: nothing here is ever drawn.
const SELF_HEALING =
  /^status\.(?:machineLink\.(?:connecting|reconnecting|degraded|restarting)|agentService\.reconnecting)$/;

/// The catalog key an item draws: undefined for words this build does not know and, given `now`, for
/// an item not yet due (`statusDueAt`).
export function statusWordsKey(
  item: Pick<StatusItem, "words" | "kind" | "level" | "since" | "showAt">,
  now?: number,
): StringKey | undefined {
  const key = Object.hasOwn(WORDS, item.words) ? WORDS[item.words] : undefined;
  if (key === undefined || now === undefined) return key;
  // The quiet bound a link coming back waits (acpmux's LINK_QUIET_MS is the same 10 s).
  const quietFrom = quietLink(item) ? item.since : undefined;
  const due = item.showAt ?? (quietFrom === undefined ? undefined : quietFrom + CONNECTION_QUIET_MS);
  return due === undefined || due <= now ? key : undefined;
}

const quietLink = (item: Pick<StatusItem, "kind" | "level" | "since">) =>
  item.kind === "machineLink" && item.level === "info" && item.since !== undefined;

/// When an item may show: its `showAt`; else, for a link coming back (an info machine-link item) sent
/// without one, the shared quiet bound after its `since`; undefined: at once.
export function statusDueAt(item: StatusItem): number | undefined {
  const quietFrom = quietLink(item) ? item.since : undefined;
  return item.showAt ?? (quietFrom === undefined ? undefined : quietFrom + CONNECTION_QUIET_MS);
}

const time = (value: unknown) => (typeof value === "number" && Number.isFinite(value) ? value : undefined);
const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);
const record = (value: unknown): Record<string, unknown> | undefined =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;

/// An item as acpmux sent it, or undefined when it is not one (an unknown kind or level). A null
/// field reads as absent.
export function readStatusItem(value: unknown): StatusItem | undefined {
  const raw = record(value);
  if (!raw || typeof raw.kind !== "string" || !KINDS.has(raw.kind)) return undefined;
  if (typeof raw.level !== "string" || !LEVELS.has(raw.level) || typeof raw.words !== "string") return undefined;
  // An older acpmux still sends a link on its way back; it says nothing here either.
  if (SELF_HEALING.test(raw.words)) return undefined;
  const item: StatusItem = { kind: raw.kind as StatusKind, level: raw.level as StatusLevel, words: raw.words };
  const subject = text(raw.subject);
  if (subject !== undefined) item.subject = subject;
  const since = time(raw.since);
  if (since !== undefined) item.since = since;
  const until = time(raw.until);
  if (until !== undefined) item.until = until;
  const showAt = time(raw.showAt);
  if (showAt !== undefined) item.showAt = showAt;
  if (typeof raw.action === "string" && ACTIONS.has(raw.action)) item.action = raw.action as StatusAction;
  return item;
}

function readFact(value: unknown): FooterFact | undefined {
  const raw = record(value);
  if (!raw || typeof raw.kind !== "string" || !FACTS.has(raw.kind)) return undefined;
  const fact: FooterFact = { kind: raw.kind as FactKind, live: raw.live === true };
  const words = text(raw.text);
  if (words !== undefined) fact.text = words;
  const count = time(raw.count);
  if (count !== undefined) fact.count = count;
  const fraction = time(raw.fraction);
  if (fraction !== undefined) fact.fraction = Math.min(1, Math.max(0, fraction));
  const since = time(raw.since);
  if (since !== undefined) fact.since = since;
  if (raw.atRest === true) fact.atRest = true;
  return fact;
}

/// A session's `composerStatus`, or undefined from an older acpmux (absent, null or malformed).
export function readComposerStatus(value: unknown): ComposerStatus | undefined {
  const raw = record(value);
  if (!raw || !Array.isArray(raw.items) || !Array.isArray(raw.facts)) return undefined;
  const items: StatusItem[] = [];
  for (let i = 0; i < raw.items.length; i += 1) {
    const parsed = readStatusItem(raw.items[i]);
    if (parsed) items.push(parsed);
  }
  const facts: FooterFact[] = [];
  for (let i = 0; i < raw.facts.length; i += 1) {
    const parsed = readFact(raw.facts[i]);
    if (parsed) facts.push(parsed);
  }
  return { items, facts };
}

/// A paused queue's item names why: the error its failed turn ended with (queuePause.ts), the pane's
/// to know (the turn's row carries it). The queue's own paused note said it before it moved into the
/// dot (RFD 0128), so the dot says no less. No reason: the item as acpmux sent it.
export function withPauseReason(items: readonly StatusItem[], reason: string | undefined): StatusItem[] {
  if (!reason) return items.slice();
  const out: StatusItem[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    out.push(
      item.kind === "queuePaused" && item.words === "status.queuePaused.paused"
        ? { ...item, words: "status.queuePaused.why", subject: reason }
        : item,
    );
  }
  return out;
}

const RANK: Record<StatusLevel, number> = { info: 0, attention: 1, problem: 2 };
const EMPTY_RECOVERY: { item?: StatusItem; wakeAt?: number } = {};

/// Worst level first, then the oldest `since` (an unknown one last): acpmux's own order.
export function byWorst(a: StatusItem, b: StatusItem): number {
  return RANK[b.level] - RANK[a.level] || (a.since ?? Number.POSITIVE_INFINITY) - (b.since ?? Number.POSITIVE_INFINITY);
}

/// One item per kind, the worst (then the oldest) of each, in `byWorst` order. Items whose words this
/// build does not know are dropped first, so they neither draw nor tint the dot.
export function dedupe(items: readonly StatusItem[]): StatusItem[] {
  const len = items.length;
  if (len === 0) return [];
  if (len === 1) {
    const only = items[0]!;
    return statusWordsKey(only) ? [only] : [];
  }
  const best = new Map<StatusKind, StatusItem>();
  for (let i = 0; i < len; i += 1) {
    const item = items[i]!;
    if (!statusWordsKey(item)) continue;
    const held = best.get(item.kind);
    if (!held || byWorst(item, held) < 0) best.set(item.kind, item);
  }
  const out: StatusItem[] = [];
  for (const item of best.values()) out.push(item);
  if (out.length > 1) out.sort(byWorst);
  return out;
}

/// The items due by `now` (`statusDueAt`) whose words this build knows.
export function shown(items: readonly StatusItem[], now: number): StatusItem[] {
  if (items.length === 0) return [];
  const out: StatusItem[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (statusWordsKey(item, now) !== undefined) out.push(item);
  }
  return out;
}

/// The earliest moment after `now` among `times`, the dot's one timer's wake; undefined when none.
export function nextWake(times: readonly (number | undefined)[], now: number): number | undefined {
  let next: number | undefined;
  for (let i = 0; i < times.length; i += 1) {
    const at = times[i];
    if (at !== undefined && at > now && (next === undefined || at < next)) next = at;
  }
  return next;
}

/// Whether an item lights and tints the dot. A provider's own state (its rate limit, its "over
/// capacity") does not: it is the provider's, not the chat's or the machine's, and it passes on its own
/// (Leo, 2026-11-29, of the lone pink dot it lit: "dont have that dot"). The card still lists it
/// whenever something else shows the dot.
export function lightsDot(item: Pick<StatusItem, "kind" | "words">): boolean {
  return item.kind !== "rateLimited" && item.words !== "status.stuck.capacity";
}

/// The worst level among `items`, or undefined for none.
export function worstLevel(items: readonly StatusItem[]): StatusLevel | undefined {
  let worst: StatusLevel | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const level = items[i]!.level;
    if (worst === undefined || RANK[level] > RANK[worst]) worst = level;
  }
  return worst;
}

/// What the pane's own connection to acpmux says (App.tsx, as HostRecoveringLine reads it).
export type HostRecovery = {
  linkDown?: boolean;
  restoring?: HostRestoring;
  failureShown?: boolean;
};

/// The pane's own recovery as a dot item, under HostRecoveringLine's rule (hostRetry.ts
/// `hostRecoveryLine`): it follows the connection's state, never a clock (Leo, 2026-11-22: "surely we
/// can think of better fixes than random timing which can shift"). "Restoring sessions…" while the
/// host says acpmux restores; a link coming back says nothing (Leo, 2026-11-24: "let's just keep
/// optimistically connecting"), nor does a failure the pane already says. No `wakeAt`: only a new
/// state changes the answer.
export function hostRecoveryItem(host: HostRecovery | undefined, now: number): { item?: StatusItem; wakeAt?: number } {
  const line = host && hostRecoveryLine({ ...host, now });
  if (line?.kind === "restoring") {
    return {
      item: {
        kind: "restoringSessions",
        level: "info",
        words: "status.restoringSessions.restoring",
        since: now - line.waitedMs,
      },
    };
  }
  return EMPTY_RECOVERY;
}

/// A send the composer holds until acpmux answers (sendWhenReady.ts), as a dot item.
export function sendsHeldItem(held: boolean): StatusItem | undefined {
  return held ? { kind: "sendsHeld", level: "info", words: "status.sendsHeld.held" } : undefined;
}

/// The last two segments of a folder path, for the card's row (the whole path is its tooltip).
export function folderTail(path: string): string {
  let end = path.length;
  while (end > 0 && (path.charCodeAt(end - 1) === 47 || path.charCodeAt(end - 1) === 92)) end -= 1;
  if (end === 0) return path;
  let lastStart = end;
  while (lastStart > 0 && path.charCodeAt(lastStart - 1) !== 47 && path.charCodeAt(lastStart - 1) !== 92)
    lastStart -= 1;
  let prevEnd = lastStart;
  while (prevEnd > 0 && (path.charCodeAt(prevEnd - 1) === 47 || path.charCodeAt(prevEnd - 1) === 92)) prevEnd -= 1;
  if (prevEnd === 0) return path;
  let prevStart = prevEnd;
  while (prevStart > 0 && path.charCodeAt(prevStart - 1) !== 47 && path.charCodeAt(prevStart - 1) !== 92)
    prevStart -= 1;
  let before = prevStart;
  while (before > 0 && (path.charCodeAt(before - 1) === 47 || path.charCodeAt(before - 1) === 92)) before -= 1;
  if (before === 0) return path;
  return `${path.slice(prevStart, prevEnd)}/${path.slice(lastStart, end)}`;
}

/// A live counter's number: up to 9, then "9+".
export function counterText(count: number): string {
  return count > 9 ? "9+" : String(Math.max(0, Math.floor(count)));
}
