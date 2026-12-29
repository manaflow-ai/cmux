// The Feed page's pure presentation (plans/cmux-next/feed-page.md section 3): the route, the Inbox
// filter, selection, drafts, choice validation for Send, answer values, the row's meta line and
// relative times. The owner (the daemon's feed client) filters, orders and groups; nothing here
// sorts the feed or keeps a copy of it. Ported from the Swift views it replaces (FeedDrafts,
// FeedChoiceValidation, FeedRelativeTime, ReportReply, FeedRowContent's meta, FeedStrings.closed).
import type { Strings } from "../shared/i18n";
import type {
  FeedApproveScope,
  FeedAttachment,
  FeedCategory,
  FeedChoiceQuestion,
  FeedConnectionFilter,
  FeedEntry,
  FeedGroup,
  FeedReport,
  FeedView,
  ViewItem,
} from "./types";
import { intl } from "../../ui/intl";

// MARK: - Route

export type FeedRouteView = "inbox" | "list" | "needs-you";
/** Where the page is shown, which decides the ground it paints: a page tab or the right sidebar. */
export type FeedSurface = "page" | "sidebar";
/** How Home's pinned Needs you section draws (FeedTunables.needsYouStyle). */
export type NeedsYouStyle = "rows" | "cards" | "bar";
/** The Inbox's detail layout (gallery variants; `split` is the default). */
export type InboxDensity = "split" | "compact" | "stacked";

export interface FeedRoute {
  view: FeedRouteView;
  surface: FeedSurface;
  style: NeedsYouStyle;
  /** The most requests Needs you lists; the rest are counted. */
  limit: number;
  density: InboxDensity;
}

export const NEEDS_YOU_LIMIT = 3;

const DEFAULT_SURFACE: Record<FeedRouteView, FeedSurface> = { inbox: "page", list: "sidebar", "needs-you": "page" };

function parseView(value: string): FeedRouteView {
  return value === "list" || value === "needs-you" ? value : "inbox";
}

function parseSurface(value: string | null | undefined, fallback: FeedSurface): FeedSurface {
  return value === "page" || value === "sidebar" ? value : fallback;
}

function parseStyle(value: string | null | undefined): NeedsYouStyle {
  return value === "cards" || value === "bar" ? value : "rows";
}

function parseDensity(value: string | null | undefined): InboxDensity {
  return value === "compact" || value === "stacked" ? value : "split";
}

function stripLeadingChar(text: string, code: number): string {
  return text.length > 0 && text.charCodeAt(0) === code ? text.slice(1) : text;
}

/**
 * `#/inbox`, `#/list?surface=sidebar`, `#/needs-you?style=cards&limit=3`. The surface and the
 * Needs you style may also come as document attributes (`data-feed-surface`, `data-feed-style`),
 * which the host sets before the page runs; the route query wins.
 */
export function parseRoute(hash: string, attributes: { surface?: string; style?: string } = {}): FeedRoute {
  const raw = stripLeadingChar(hash, 35 /* # */);
  const q = raw.indexOf("?");
  const path = q < 0 ? raw : raw.slice(0, q);
  const view = parseView(stripLeadingChar(path, 47 /* / */));
  if (q < 0) {
    return {
      view,
      surface: parseSurface(attributes.surface, DEFAULT_SURFACE[view]),
      style: parseStyle(attributes.style),
      limit: NEEDS_YOU_LIMIT,
      density: "split",
    };
  }
  const q2 = raw.indexOf("?", q + 1);
  const params = new URLSearchParams(q2 < 0 ? raw.slice(q + 1) : raw.slice(q + 1, q2));
  const limitRaw = params.get("limit");
  const limit = limitRaw !== null ? Number(limitRaw) : Number.NaN;
  return {
    view,
    surface: parseSurface(params.get("surface") ?? attributes.surface, DEFAULT_SURFACE[view]),
    style: parseStyle(params.get("style") ?? attributes.style),
    limit: Number.isInteger(limit) && limit > 0 ? limit : NEEDS_YOU_LIMIT,
    density: parseDensity(params.get("density")),
  };
}

/**
 * The item the app asks the Inbox to show (`#/inbox?surface=page&item=<id>`): Needs you's request
 * whose own tab is gone opens the Inbox on it. It is a one-time request, not part of the route.
 */
export function routeItem(hash: string): string | undefined {
  const raw = stripLeadingChar(hash, 35 /* # */);
  const q = raw.indexOf("?");
  if (q < 0) return undefined;
  const path = raw.slice(0, q);
  if (stripLeadingChar(path, 47 /* / */) !== "inbox") return undefined;
  const q2 = raw.indexOf("?", q + 1);
  const query = q2 < 0 ? raw.slice(q + 1) : raw.slice(q + 1, q2);
  if (!query.includes("item") && !query.includes("%")) return undefined;
  return new URLSearchParams(query).get("item") || undefined;
}

/** `hash` without its `item` request, so the same request sent again changes the fragment. */
export function withoutRouteItem(hash: string): string {
  const raw = stripLeadingChar(hash, 35 /* # */);
  const q = raw.indexOf("?");
  if (q < 0) return `#${raw}`;
  const path = raw.slice(0, q);
  const q2 = raw.indexOf("?", q + 1);
  const params = new URLSearchParams(q2 < 0 ? raw.slice(q + 1) : raw.slice(q + 1, q2));
  params.delete("item");
  const rest = params.toString();
  return rest ? `#${path}?${rest}` : `#${path}`;
}

// MARK: - Inbox filter (client view state)

/** `reports` shows the reports basket in place of the item list, so it filters no items. */
export type InboxConnection = FeedConnectionFilter | "reports";

export interface InboxFilter {
  connection: InboxConnection;
  category: FeedCategory;
  query: string;
}

export const DEFAULT_FILTER: InboxFilter = { connection: "feed", category: "all", query: "" };
export const CATEGORIES: readonly FeedCategory[] = ["all", "unread", "needs_you", "notices"];
export const CATEGORY_LABEL: Record<FeedCategory, string> = {
  all: "feed.allItems",
  unread: "feed.unread",
  needs_you: "group.needsYou",
  notices: "feed.notices",
};

// MARK: - Items

export const isRequest = (item: ViewItem) => item.kind !== "notice";
export const isOpenRequest = (item: ViewItem) => isRequest(item) && item.state === "open";
export const isUnread = (item: ViewItem) => item.read_at == null;
export const isArchived = (item: ViewItem) => item.archived_at != null;
export const isLocal = (item: ViewItem) => item.home.startsWith("local:");
const HIGH = new Set(["high", "urgent"]);
/** The kind's default priority (feed.md 3.4): notices, reviews and custom kinds are normal. */
const defaultPriority = (kind: string) =>
  kind === "notice" || kind === "review" || kind.startsWith("x-") ? "normal" : "high";
export const isUrgent = (item: ViewItem) =>
  isOpenRequest(item) && HIGH.has(item.priority ?? defaultPriority(item.kind));

/** A GitHub item (FeedInboxFilter.isGitHub): its actions card shows in the detail. */
export function isGitHub(item: ViewItem): boolean {
  return item.dedupe_key?.startsWith("github:") === true || item.poster.label === "GitHub";
}

/** "Claude Code · api-server" (FeedPoster.displayLabel). */
export function posterLabel(item: ViewItem): string {
  const { harness, label } = item.poster;
  if (!harness) return label;
  return label ? `${harness} · ${label}` : harness;
}

/** The edit's diff: the one the approve action names, else the first diff attachment. */
export function diffAttachment(item: ViewItem): FeedAttachment | undefined {
  const attachments = item.attachments;
  if (!attachments || attachments.length === 0) return undefined;
  const named = item.prompt?.action?.diff;
  if (named) {
    for (let i = 0; i < attachments.length; i += 1) {
      if (attachments[i]!.id === named) return attachments[i]!;
    }
  }
  for (let i = 0; i < attachments.length; i += 1) {
    const a = attachments[i]!;
    if (a.mime === "text/x-diff" || a.mime === "text/x-patch" || a.name.endsWith(".diff") || a.name.endsWith(".patch"))
      return a;
  }
  return undefined;
}

/** The closed state of a request, for its row and the late-answer notice (FeedStrings.closed). */
export function closedStatus(item: ViewItem, strings: Pick<Strings, "t" | "format">): string | undefined {
  switch (item.state) {
    case "open":
      return undefined;
    case "answered": {
      const device = item.answer?.device;
      return device ? strings.format("item.answeredOn", device) : strings.t("item.answered");
    }
    case "expired":
      return strings.t("item.expired");
    case "cancelled":
      if (item.cancel?.reason === "declined") return strings.t("item.declined");
      if (item.cancel?.reason === "answered_elsewhere") return strings.t("item.answeredInTerminal");
      return strings.t("item.cancelled");
  }
}

/** "Claude Code · api-server › Fix login · Expired · ×2 · 3 items" (FeedRowCell's meta line). */
export function metaLine(item: ViewItem, threadCount: number, strings: Pick<Strings, "t" | "format">): string {
  let out = "";
  const who = item.row.who;
  if (who && who.trim() !== "") out = who;
  const where = item.row.where;
  if (where && where.trim() !== "") out = out ? `${out} · ${where}` : where;
  const closed = closedStatus(item, strings);
  if (closed && closed.trim() !== "") out = out ? `${out} · ${closed}` : closed;
  if ((item.count ?? 1) > 1) {
    const badge = `×${item.count}`;
    out = out ? `${out} · ${badge}` : badge;
  }
  if (threadCount > 1) {
    const thread = strings.format("item.threadCount", String(threadCount));
    out = out ? `${out} · ${thread}` : thread;
  }
  return out;
}

// MARK: - Times (they advance only on events and actions: nothing ticks while the page is idle)

export const MAX_RELATIVE_FORMATS = 64;
const relativeFormats = new Map<string, Intl.NumberFormat>();

export function relativeFormatsCacheSizeForTest(): number {
  return relativeFormats.size;
}

export function resetRelativeFormatsCacheForTest(): void {
  relativeFormats.clear();
}

/** "40s", "3m", "2h", "1d": one unit, rounded down, localized (FeedRelativeTime). */
export function relativeTime(at: number, now: number, language: string): string {
  const seconds = Math.max(0, (now - at) / 1000);
  let unit: Intl.NumberFormatOptions["unit"];
  let size: number;
  if (seconds < 60) {
    unit = "second";
    size = 1;
  } else if (seconds < 3_600) {
    unit = "minute";
    size = 60;
  } else if (seconds < 86_400) {
    unit = "hour";
    size = 3_600;
  } else {
    unit = "day";
    size = 86_400;
  }
  const key = `${language}:${unit}`;
  let format = relativeFormats.get(key);
  if (format) {
    relativeFormats.delete(key);
    relativeFormats.set(key, format);
  } else {
    format = intl.NumberFormat(language, { style: "unit", unit, unitDisplay: "narrow" });
    if (relativeFormats.size >= MAX_RELATIVE_FORMATS) {
      const oldest = relativeFormats.keys().next().value;
      if (oldest !== undefined) relativeFormats.delete(oldest);
    }
    relativeFormats.set(key, format);
  }
  return format.format(Math.floor(seconds / size));
}

const FULL_DATE_OPTS: Intl.DateTimeFormatOptions = { dateStyle: "medium", timeStyle: "short" };
const SHORT_TIME_OPTS: Intl.DateTimeFormatOptions = { timeStyle: "short" };
const LONG_DATE_TIME_OPTS: Intl.DateTimeFormatOptions = { dateStyle: "long", timeStyle: "short" };
const dateTimeFormats = new Map<string, Intl.DateTimeFormat>();

function getDateTimeFormat(kind: string, language: string, options: Intl.DateTimeFormatOptions): Intl.DateTimeFormat {
  const key = `${kind}:${language}`;
  let format = dateTimeFormats.get(key);
  if (format) {
    dateTimeFormats.delete(key);
    dateTimeFormats.set(key, format);
    return format;
  }
  format = intl.DateTimeFormat(language, options);
  if (dateTimeFormats.size >= MAX_RELATIVE_FORMATS) {
    const oldest = dateTimeFormats.keys().next().value;
    if (oldest !== undefined) dateTimeFormats.delete(oldest);
  }
  dateTimeFormats.set(key, format);
  return format;
}

/** "Oct 26, 2026 at 9:12 AM": a row time's tooltip. */
export function fullDate(at: number, language: string): string {
  return getDateTimeFormat("full", language, FULL_DATE_OPTS).format(at);
}

export function shortTime(at: number, language: string): string {
  return getDateTimeFormat("short", language, SHORT_TIME_OPTS).format(at);
}

export function longDateTime(at: number, language: string): string {
  return getDateTimeFormat("long", language, LONG_DATE_TIME_OPTS).format(at);
}

// MARK: - Lines (what a list draws, top to bottom)

/** One Feed row is 66 px with a detail line, 48 without; a group title 30 (FeedRowsView). */
export const ROW_HEIGHT = 66;
export const SHORT_ROW_HEIGHT = 48;
export const HEADER_HEIGHT = 30;

export type FeedLine =
  | { type: "header"; id: string; title: string; count: number }
  | { type: "row"; id: string; entry: FeedEntry; threadCount: number; pending: boolean; selected: boolean };

export function lineHeight(line: FeedLine): number {
  if (line.type === "header") return HEADER_HEIGHT;
  return line.entry.item.row.detail ? ROW_HEIGHT : SHORT_ROW_HEIGHT;
}

const GROUP_TITLE: Partial<Record<FeedGroup["id"], string>> = {
  needs_you: "group.needsYou",
  today: "group.today",
  earlier: "group.earlier",
};

function entryIsPending(entry: FeedEntry, pending: (item: ViewItem) => boolean): boolean {
  if (pending(entry.item)) return true;
  const members = entry.members;
  for (let i = 0; i < members.length; i += 1) {
    if (pending(members[i]!)) return true;
  }
  return false;
}

function entryIsSelected(entry: FeedEntry, shown: string): boolean {
  if (entry.item.id === shown) return true;
  const members = entry.members;
  for (let i = 0; i < members.length; i += 1) {
    if (members[i]!.id === shown) return true;
  }
  return false;
}

/** The Inbox column: each group's title and count, then one row per item or collapsed thread. */
export function inboxLines(
  groups: readonly FeedGroup[],
  shown: string | undefined,
  pending: (item: ViewItem) => boolean,
  t: (key: string) => string,
): FeedLine[] {
  const lines: FeedLine[] = [];
  for (let g = 0; g < groups.length; g += 1) {
    const group = groups[g]!;
    const title = GROUP_TITLE[group.id];
    const entries = group.entries;
    if (!title || entries.length === 0) continue;
    lines.push({ type: "header", id: `header:${group.id}`, title: t(title), count: entries.length });
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      lines.push({
        type: "row",
        id: entry.id,
        entry,
        threadCount: 1 + entry.members.length,
        pending: entryIsPending(entry, pending),
        selected: shown !== undefined && entryIsSelected(entry, shown),
      });
    }
  }
  return lines;
}

/** The list variant's rows after its request cards (the `rest` group). */
export function restLines(
  groups: readonly FeedGroup[],
  selection: string | undefined,
  pending: (item: ViewItem) => boolean,
): FeedLine[] {
  let entries: FeedEntry[] | undefined;
  for (let g = 0; g < groups.length; g += 1) {
    if (groups[g]!.id === "rest") {
      entries = groups[g]!.entries;
      break;
    }
  }
  if (!entries || entries.length === 0) return [];
  const out: FeedLine[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    out.push({
      type: "row",
      id: entry.id,
      entry,
      threadCount: 1,
      pending: pending(entry.item),
      selected: entry.item.id === selection,
    });
  }
  return out;
}

/** The view is hydrated, so an empty one means nothing waits: the cloud owner's snapshot came for this
 * account (`loaded`; the daemon keeps it through a later reconnect), or there is no cloud part (signed
 * out). Before that (connecting, or after a first connection that failed) an empty view is still
 * loading, never "Nothing new". */
export function isHydrated(view: FeedView | undefined): view is FeedView {
  if (!view) return false;
  return view.loaded || (view.connection.state === "disconnected" && view.connection.reason === "signed_out");
}

export function groupEntries(view: FeedView | undefined, id: FeedGroup["id"]): FeedEntry[] {
  if (!view) return [];
  const groups = view.groups;
  for (let i = 0; i < groups.length; i += 1) {
    if (groups[i]!.id === id) return groups[i]!.entries;
  }
  return [];
}

export function allItems(groups: readonly FeedGroup[]): ViewItem[] {
  const out: ViewItem[] = [];
  for (let g = 0; g < groups.length; g += 1) {
    const entries = groups[g]!.entries;
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      out.push(entry.item);
      const members = entry.members;
      for (let m = 0; m < members.length; m += 1) out.push(members[m]!);
    }
  }
  return out;
}

/** The selected item when the filtered groups still hold it (FeedInboxFilter.selectedItem). */
export function shownItem(groups: readonly FeedGroup[], selection: string | undefined): ViewItem | undefined {
  if (!selection) return undefined;
  for (let g = 0; g < groups.length; g += 1) {
    const entries = groups[g]!.entries;
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      if (entry.item.id === selection) return entry.item;
      const members = entry.members;
      for (let m = 0; m < members.length; m += 1) {
        if (members[m]!.id === selection) return members[m]!;
      }
    }
  }
  return undefined;
}

/** The entry (item or collapsed thread) an item belongs to. */
export function entryOf(groups: readonly FeedGroup[], id: string): FeedEntry | undefined {
  for (let g = 0; g < groups.length; g += 1) {
    const entries = groups[g]!.entries;
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      if (entry.item.id === id) return entry;
      const members = entry.members;
      for (let m = 0; m < members.length; m += 1) {
        if (members[m]!.id === id) return entry;
      }
    }
  }
  return undefined;
}

/** Up/Down over a list's rows: the next row's item, past the ends it stays. */
export function moveSelection(
  lines: readonly FeedLine[],
  current: string | undefined,
  delta: 1 | -1,
): string | undefined {
  let firstId: string | undefined;
  let prevId: string | undefined;
  let lastId: string | undefined;
  let found = false;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (line.type !== "row") continue;
    const id = line.entry.item.id;
    if (found) return id;
    if (firstId === undefined) firstId = id;
    if (line.selected || id === current) {
      if (delta < 0) return prevId ?? id;
      found = true;
    }
    prevId = id;
    lastId = id;
  }
  if (firstId === undefined) return current;
  if (found) return lastId;
  return delta > 0 ? firstId : lastId;
}

// MARK: - Drafts (unsent answers, per item; client view state shared by every layout)

export interface ChoiceSelection {
  selected: string[];
  other?: string;
}

export interface Drafts {
  choices: Record<string, Record<string, ChoiceSelection>>;
  replies: Record<string, string>;
  scopes: Record<string, FeedApproveScope>;
}

export const EMPTY_DRAFTS: Drafts = { choices: {}, replies: {}, scopes: {} };

export function draftChoice(drafts: Drafts, item: string, question: string): ChoiceSelection {
  return drafts.choices[item]?.[question] ?? { selected: [] };
}

function withChoice(drafts: Drafts, item: string, question: string, selection: ChoiceSelection): Drafts {
  return { ...drafts, choices: { ...drafts.choices, [item]: { ...drafts.choices[item], [question]: selection } } };
}

/** Toggles an option; a single-select question keeps one option and drops "Other". */
export function toggleChoice(drafts: Drafts, item: string, question: FeedChoiceQuestion, option: string): Drafts {
  const current = draftChoice(drafts, item, question.id);
  let next: ChoiceSelection;
  if (current.selected.includes(option))
    next = { ...current, selected: current.selected.filter((id) => id !== option) };
  else if (question.multi) next = { ...current, selected: [...current.selected, option] };
  else next = { selected: [option] };
  return withChoice(drafts, item, question.id, next);
}

/** Typing "Other" on a single-select question clears its picked option. */
export function setOther(drafts: Drafts, item: string, question: FeedChoiceQuestion, text: string): Drafts {
  const current = draftChoice(drafts, item, question.id);
  const next: ChoiceSelection = { selected: !question.multi && text ? [] : current.selected, other: text };
  return withChoice(drafts, item, question.id, next);
}

export function setReply(drafts: Drafts, item: string, text: string): Drafts {
  return { ...drafts, replies: { ...drafts.replies, [item]: text } };
}

export function setScope(drafts: Drafts, item: string, scope: FeedApproveScope): Drafts {
  return { ...drafts, scopes: { ...drafts.scopes, [item]: scope } };
}

export function clearDrafts(drafts: Drafts, item: string): Drafts {
  const hasChoice = Object.hasOwn(drafts.choices, item);
  const hasReply = Object.hasOwn(drafts.replies, item);
  const hasScope = Object.hasOwn(drafts.scopes, item);
  if (!hasChoice && !hasReply && !hasScope) return drafts;
  let choices = drafts.choices;
  if (hasChoice) {
    const { [item]: _choice, ...rest } = drafts.choices;
    choices = rest;
  }
  let replies = drafts.replies;
  if (hasReply) {
    const { [item]: _reply, ...rest } = drafts.replies;
    replies = rest;
  }
  let scopes = drafts.scopes;
  if (hasScope) {
    const { [item]: _scope, ...rest } = drafts.scopes;
    scopes = rest;
  }
  return { choices, replies, scopes };
}

// MARK: - Choice validation (the owner checks again against the kind's schema)

export type ChoiceIssue =
  | { kind: "unanswered"; question: string }
  | { kind: "tooMany"; question: string }
  | { kind: "unknownOption"; question: string; option: string }
  | { kind: "unknownQuestion"; question: string }
  | { kind: "otherNotAllowed"; question: string };

export function choiceIssues(
  answers: Record<string, ChoiceSelection>,
  questions: readonly FeedChoiceQuestion[],
): ChoiceIssue[] {
  const issues: ChoiceIssue[] = [];
  const known = new Set<string>();
  for (let i = 0; i < questions.length; i += 1) known.add(questions[i]!.id);
  const answerIds = Object.keys(answers);
  if (answerIds.length > 0) {
    let hasUnknown = false;
    for (let i = 0; i < answerIds.length; i += 1) {
      if (!known.has(answerIds[i]!)) {
        hasUnknown = true;
        break;
      }
    }
    if (hasUnknown) {
      answerIds.sort();
      for (let i = 0; i < answerIds.length; i += 1) {
        const id = answerIds[i]!;
        if (!known.has(id)) issues.push({ kind: "unknownQuestion", question: id });
      }
    }
  }
  for (let i = 0; i < questions.length; i += 1) {
    const question = questions[i]!;
    const selection = answers[question.id];
    const selected = selection?.selected;
    const other = selection?.other?.trim() ?? "";
    if (selected && selected.length > 0) {
      const options = new Set<string>();
      for (let o = 0; o < question.options.length; o += 1) options.add(question.options[o]!.id);
      for (let s = 0; s < selected.length; s += 1) {
        const option = selected[s]!;
        if (!options.has(option)) issues.push({ kind: "unknownOption", question: question.id, option });
      }
    }
    if (other && !question.allow_other) issues.push({ kind: "otherNotAllowed", question: question.id });
    const uniqueSelected =
      !selected || selected.length <= 1
        ? (selected?.length ?? 0)
        : selected.length === 2
          ? selected[0] === selected[1]
            ? 1
            : 2
          : new Set(selected).size;
    const count = uniqueSelected + (other ? 1 : 0);
    if (count === 0) issues.push({ kind: "unanswered", question: question.id });
    else if (count > 1 && !question.multi) issues.push({ kind: "tooMany", question: question.id });
  }
  return issues;
}

/** The answer with blank "Other" text removed, or undefined while it has issues. */
export function normalizedChoice(
  answers: Record<string, ChoiceSelection>,
  questions: readonly FeedChoiceQuestion[],
): Record<string, ChoiceSelection> | undefined {
  if (choiceIssues(answers, questions).length) return undefined;
  const out: Record<string, ChoiceSelection> = {};
  for (let i = 0; i < questions.length; i += 1) {
    const question = questions[i]!;
    const selection = answers[question.id] ?? { selected: [] };
    const other = selection.other?.trim() ?? "";
    out[question.id] = other ? { selected: selection.selected, other } : { selected: selection.selected };
  }
  return out;
}

/** One single-select question: a tap on an option answers. */
export function isOneTap(questions: readonly FeedChoiceQuestion[]): boolean {
  return questions.length === 1 && !questions[0]!.multi && !questions[0]!.allow_other;
}

// MARK: - Answer values (feed.md 3.4 "Answer value"; FeedWireEncode.answer)

export const Answers = {
  text: (text: string) => ({ text }),
  choice: (answers: Record<string, ChoiceSelection>) => ({ answers }),
  approve: (decision: "allow" | "deny", scope?: FeedApproveScope) =>
    decision === "allow" && scope ? { decision, scope } : { decision },
  confirm: (confirmed: boolean) => ({ confirmed }),
  review: (verdict: "approve" | "request_changes", comment?: string) => (comment ? { verdict, comment } : { verdict }),
  handoff: (status: "taken_over") => ({ status }),
};

/** A Needs you row answers in place only with one click; a question or a choice opens instead. */
export function answersInline(item: ViewItem): boolean {
  return item.kind !== "notice" && item.kind !== "question" && item.kind !== "choice";
}

export function approveScopes(item: ViewItem): FeedApproveScope[] {
  const scopes = item.prompt?.scopes ?? [];
  return scopes.length ? scopes : ["once"];
}

export const SCOPE_LABEL: Record<FeedApproveScope, string> = {
  once: "scope.once",
  session: "scope.session",
  always: "scope.always",
};

// MARK: - Needs you

export function splitNeedsYou<T>(requests: readonly T[], limit: number): { shown: T[]; more: number } {
  const keep = Math.max(1, limit);
  return { shown: requests.slice(0, keep), more: Math.max(0, requests.length - keep) };
}

// MARK: - Snooze

export type SnoozeFor = "hour" | "tomorrow";

export function snoozeUntil(now: number, length: SnoozeFor): number {
  return now + (length === "hour" ? 3_600_000 : 86_400_000);
}

// MARK: - Reports

export interface ReportReply {
  session: string;
  text: string;
  promptId: string;
}

/** A reply sent again (same session and text) keeps the id of the one that was not sent, so a
 * send that passed its deadline after acpmux queued it is delivered once (ReportReply). */
export function reportReply(
  session: string,
  text: string,
  previous: ReportReply | undefined,
  mint: () => string,
): ReportReply {
  const promptId = previous && previous.session === session && previous.text === text ? previous.promptId : mint();
  return { session, text, promptId };
}

export function reconcileReportSelection(reports: readonly FeedReport[], selection: string | undefined) {
  if (selection) {
    for (let i = 0; i < reports.length; i += 1) {
      if (reports[i]!.id === selection) return selection;
    }
  }
  return reports[0]?.id;
}

// MARK: - Icons

/** A row's tint (FeedGlyph): attention for an urgent request, the text for an open one. */
export function glyphTone(item: ViewItem): "attention" | "primary" | "secondary" | "tertiary" {
  if (isOpenRequest(item)) return item.row.urgent ? "attention" : "primary";
  if (item.row.dimmed || item.state === "expired" || item.state === "cancelled") return "tertiary";
  return "secondary";
}
