// A message's age and its exact time, as Claude Code desktop writes them in a message's hover row:
// "just now" under a minute, then "5 minutes ago", "1 hour ago", "yesterday", "3 days ago",
// "last week", "2 months ago", "last year" (it never switches to a date there), and on hover
// "Oct 20, 2026, 10:16 PM". Intl words both in the pane's language.
import { hasTimestamp } from "./timestamps";
import { intl } from "../../../ui/intl";

/// Claude's units, largest first, in seconds: the age reads in the largest one it has reached.
const UNITS: readonly (readonly [Intl.RelativeTimeFormatUnit, number])[] = [
  ["year", 31_536_000],
  ["month", 2_592_000],
  ["week", 604_800],
  ["day", 86_400],
  ["hour", 3_600],
  ["minute", 60],
];

// Newly mounted messages share the pane's language. Keep one formatter, not one per message
// or an unbounded map of locale strings. Default-locale fallbacks stay live and uncached.
const RELATIVE_AUTO: Intl.RelativeTimeFormatOptions = { numeric: "auto" };

let lastWords: { locale: string; formatter: Intl.RelativeTimeFormat; englishNow: boolean } | undefined;
function relativeWords(locale?: string) {
  if (locale !== undefined && lastWords?.locale === locale) return lastWords;
  const formatter = intl.RelativeTimeFormat(locale, RELATIVE_AUTO);
  const words = { formatter, englishNow: formatter.resolvedOptions().locale.toLowerCase().startsWith("en") };
  if (locale !== undefined && Intl.RelativeTimeFormat.supportedLocalesOf(locale).length)
    lastWords = { locale, ...words };
  return words;
}

/// `at`'s age at `now`, in `locale`.
export function relativeTime(at: number, now: number, locale?: string): string {
  // A time past `now` is a prompt the minute clock (clock.ts) has not caught up with, or another
  // computer's clock running ahead: it reads as just sent, never "in 1 minute".
  const seconds = Math.round(Math.min(0, at - now) / 1000);
  const age = -seconds;
  const words = relativeWords(locale);
  if (age < 60) {
    // English says "just now" (Claude's words); other languages their own word for now.
    // l10n-allow: English only by design (Claude's wording); every other language gets Intl's own word.
    return words.englishNow ? "just now" : words.formatter.format(0, "second");
  }
  let unit: Intl.RelativeTimeFormatUnit = "minute";
  let size = 60;
  for (let i = 0; i < UNITS.length; i += 1) {
    const entry = UNITS[i]!;
    if (age >= entry[1]) {
      unit = entry[0];
      size = entry[1];
      break;
    }
  }
  // The count rounds within its unit, as Claude's does (Math.round on the negative count: 90
  // minutes is "1 hour ago", 36 hours "yesterday"); "auto" says "yesterday", "last week".
  return words.formatter.format(Math.round(seconds / size), unit);
}

/// Claude's exact time for a message: "Oct 20, 2026, 10:16 PM" in en-US, the same fields in
/// `locale`'s order and words ("20. Okt. 2026, 22:16" in German).
const EXACT: Intl.DateTimeFormatOptions = {
  year: "numeric",
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "2-digit",
};
const EXACT_NO_YEAR: Intl.DateTimeFormatOptions = {
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "2-digit",
};
const DATE_SAME_YEAR: Intl.DateTimeFormatOptions = { month: "short", day: "numeric" };
const DATE_OTHER_YEAR: Intl.DateTimeFormatOptions = { month: "short", day: "numeric", year: "numeric" };
const TIME_ONLY: Intl.DateTimeFormatOptions = { hour: "numeric", minute: "2-digit" };
const DECIMAL_DIGIT_RE = /\p{Nd}/gu;

/// `at` as Claude's hover tooltip writes it, in `locale`.
export function exactTime(at: number, locale?: string): string {
  try {
    return intl.DateTimeFormat(locale, EXACT).format(at);
  } catch {
    // A language tag Intl does not take: the system's.
    return intl.DateTimeFormat(undefined, EXACT).format(at);
  }
}

/// A reply's time in its action row, as ChatGPT writes it there on hover: "Oct 18, 5:41 AM", the
/// year added only when it is not `now`'s ("Oct 18, 2025, 5:41 AM"), in `locale`'s order and words.
export function replyTime(at: number, now: number, locale?: string): string {
  const sameYear = new Date(at).getFullYear() === new Date(now).getFullYear();
  const fields = sameYear ? EXACT_NO_YEAR : EXACT;
  try {
    return intl.DateTimeFormat(locale, fields).format(at);
  } catch {
    return intl.DateTimeFormat(undefined, fields).format(at);
  }
}

/// The reply menu's quiet header, as ChatGPT writes it: today's or yesterday's time,
/// otherwise the exact date. Format on opening only; no clock or idle work is needed.
export function replyMenuTime(at: number, now: number, locale?: string): string {
  if (!hasTimestamp(at)) return "";
  if (Math.abs(at - now) > 3 * 86_400_000) return exactTime(at, locale);
  const date = new Date(at);
  const today = new Date(now);
  const day = new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
  const current = new Date(today.getFullYear(), today.getMonth(), today.getDate()).getTime();
  const delta = Math.round((day - current) / 86_400_000);
  if (delta !== 0 && delta !== -1) return exactTime(at, locale);
  try {
    const relative = intl.RelativeTimeFormat(locale, RELATIVE_AUTO).format(delta, "day");
    const label = relative.charAt(0).toLocaleUpperCase(locale) + relative.slice(1);
    return `${label}, ${intl.DateTimeFormat(locale, TIME_ONLY).format(date)}`;
  } catch {
    return exactTime(at, locale);
  }
}

/// The age every message row writes, a prompt's and a reply's alike (Leo, 2026-11-08: "the
/// timestamps for the agent and then the timestamps for the user, they need to be congruent"):
/// "just now" under a minute, then whole minutes ("59 minutes ago"), whole hours up to a day
/// ("23 hours ago"), days ("yesterday", "6 days ago") up to a week, then the date ("Oct 18"; the
/// year only when it is not `now`'s). Counts are floored, so a label never reads ahead of its unit
/// ("24 hours ago", "60 minutes ago"). The exact time is the row's tooltip (exactTime).
const MESSAGE_UNITS: readonly (readonly [Intl.RelativeTimeFormatUnit, number])[] = [
  ["day", 86_400],
  ["hour", 3_600],
  ["minute", 60],
];
/// A week, in seconds: from here a message's age is its date.
const MESSAGE_DATE_AFTER = 7 * 86_400;

/// `at`'s age at `now` in a message row, in `locale`.
export function messageAge(at: number, now: number, locale?: string): string {
  // A time past `now` (the minute clock behind, another computer's clock ahead) is just sent.
  const age = Math.floor(Math.max(0, now - at) / 1000);
  if (age >= MESSAGE_DATE_AFTER || !Number.isFinite(age)) return messageDate(at, now, locale);
  const words = relativeWords(locale);
  for (let i = 0; i < MESSAGE_UNITS.length; i += 1) {
    const unit = MESSAGE_UNITS[i]!;
    if (age >= unit[1]) return words.formatter.format(-Math.floor(age / unit[1]), unit[0]);
  }
  // l10n-allow: English only by design (Claude's wording); every other language gets Intl's own word.
  return words.englishNow ? "just now" : words.formatter.format(0, "second");
}

/// A message's date once it is a week old: "Oct 18", or "Oct 18, 2025" in another year.
function messageDate(at: number, now: number, locale?: string): string {
  const sameYear = new Date(at).getFullYear() === new Date(now).getFullYear();
  const fields = sameYear ? DATE_SAME_YEAR : DATE_OTHER_YEAR;
  try {
    return intl.DateTimeFormat(locale, fields).format(at);
  } catch {
    return intl.DateTimeFormat(undefined, fields).format(at);
  }
}

/// Every wording a prompt's age takes in its first hour in `locale`, one per line ("just now",
/// "1 minute ago", "59 minutes ago"; Polish adds "22 minuty temu", wider than "59 minut temu"): the row
/// lays them out in a hidden line so the widest sets its width (conversation.css `.cv-user__time::before`).
/// Digits are tabular there, so one line per wording; kept per language, 60 labels once.
export const MAX_AGES_WIDEST = 32;
const agesWidest = new Map<string, string>();

export function agesWidestCacheSizeForTest(): number {
  return agesWidest.size;
}

export function resetAgesWidestCacheForTest(): void {
  agesWidest.clear();
}

export function messageAgeWidest(locale?: string): string {
  const key = locale ?? "";
  const kept = agesWidest.get(key);
  if (kept !== undefined) {
    agesWidest.delete(key);
    agesWidest.set(key, kept);
    return kept;
  }
  const lines = new Map<string, string>();
  for (let minute = 0; minute < 60; minute += 1) {
    const label = messageAge(0, minute * 60_000 + 30_000, locale);
    lines.set(label.replace(DECIMAL_DIGIT_RE, "0"), label);
  }
  let widest = "";
  for (const label of lines.values()) widest = widest ? `${widest}\n${label}` : label;
  if (agesWidest.size >= MAX_AGES_WIDEST) {
    const oldest = agesWidest.keys().next().value;
    if (oldest !== undefined) agesWidest.delete(oldest);
  }
  agesWidest.set(key, widest);
  return widest;
}

/** First shared wall-clock minute where messageAge's text changes. Once it is a date, that is only
 * the new year, when its year appears (nextReplyTime); a date from an earlier year holds no timer. */
export function nextMessageAge(at: number, now: number): number {
  if (!Number.isFinite(at)) return Infinity;
  const age = Math.max(0, now - at);
  if (age >= MESSAGE_DATE_AFTER * 1000) return nextReplyTime(at, now);
  let unitSec = 60;
  for (let i = 0; i < MESSAGE_UNITS.length; i += 1) {
    const length = MESSAGE_UNITS[i]![1];
    if (age >= length * 1000) {
      unitSec = length;
      break;
    }
  }
  const size = unitSec * 1000;
  const change = Math.min(at + (Math.floor(age / size) + 1) * size, at + MESSAGE_DATE_AFTER * 1000);
  return Math.max(now + 60_000, Math.ceil(change / 60_000) * 60_000);
}

/** First shared wall-clock minute where relativeTime's unit or rounded count changes. */
export function nextRelativeTime(at: number, now: number): number {
  if (!Number.isFinite(at)) return Infinity;
  const age = -Math.round(Math.min(0, at - now) / 1000);
  let unitIndex = -1;
  for (let i = 0; i < UNITS.length; i += 1) {
    if (age >= UNITS[i]![1]) {
      unitIndex = i;
      break;
    }
  }
  const size = unitIndex < 0 ? 60 : UNITS[unitIndex][1];
  const count = -Math.round(-age / size);
  const nextCount = unitIndex < 0 ? 60 : Math.floor((count + 0.5) * size) + 1;
  const nextUnit = unitIndex > 0 ? UNITS[unitIndex - 1][1] : Infinity;
  // relativeTime first rounds negative seconds, then the negative unit count. Ties round toward
  // zero, so the new second starts one millisecond after its half-second boundary.
  const change = at + (Math.min(nextCount, nextUnit) - 0.5) * 1000 + 1;
  return Math.max(now + 60_000, Math.ceil(change / 60_000) * 60_000);
}

/** replyTime's exact timestamp changes only when its year suffix appears or disappears. */
export function nextReplyTime(at: number, now: number): number {
  if (!Number.isFinite(at)) return Infinity;
  const year = new Date(now).getFullYear();
  const target = new Date(at).getFullYear();
  return target < year ? Infinity : new Date(target === year ? year + 1 : target, 0, 1).getTime();
}
