// Timestamp lines between turns ("Sun, Sep 13 at 7:55 PM", "Yesterday 8:16 PM"). After the
// reference prototype's src/conversation/timestamps.ts:
//
// - which turns: each turn contributes its prompt (sent at the turn's start) and, when it has
//   one, its final answer (when that started). A turn gets a line above it when its prompt is
//   the thread's first and over an hour old, or when it comes more than an hour after the
//   previous turn's answer. A day change alone draws no line.
// - wording: calendar days before now ≤ 1 → "Today" / "Yesterday", ≤ 7 → the weekday,
//   ≤ 365 → "Sun, Sep 13", else "Sep 13, 2025"; dates past seven days use the locale's
//   combined date and time format.
import { intl } from "../../../ui/intl";

const HOUR_MS = 36e5;
const MAX_DATE_MS = 8.64e15;
const DAY_CACHE_CAP = 64;
const TZ_OPTS_CAP = 32;

const DAY_PARTS_OPTS: Intl.DateTimeFormatOptions = { year: "numeric", month: "numeric", day: "numeric" };
const RELATIVE_AUTO_OPTS: Intl.RelativeTimeFormatOptions = { numeric: "auto" };

type TzFormatOpts = {
  readonly dayParts: Intl.DateTimeFormatOptions;
  readonly time: Intl.DateTimeFormatOptions;
  readonly weekday: Intl.DateTimeFormatOptions;
  readonly shortDateTime: Intl.DateTimeFormatOptions;
  readonly longDateTime: Intl.DateTimeFormatOptions;
};

const DEFAULT_TZ_OPTS: TzFormatOpts = {
  dayParts: DAY_PARTS_OPTS,
  time: { hour: "numeric", minute: "2-digit" },
  weekday: { weekday: "long" },
  shortDateTime: { weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" },
  longDateTime: { month: "short", day: "numeric", year: "numeric", hour: "numeric", minute: "2-digit" },
};

const tzOptsCache = new Map<string, TzFormatOpts>();
const dayNumberCache = new WeakMap<Intl.DateTimeFormat, Map<number, number>>();
let lastDefaultDtf: Intl.DateTimeFormat | undefined;
let lastDefaultLocale = "";

function formatOptsFor(timeZone: string | undefined): TzFormatOpts {
  if (timeZone === undefined) return DEFAULT_TZ_OPTS;
  let cached = tzOptsCache.get(timeZone);
  if (cached) return cached;
  cached = {
    dayParts: { timeZone, year: "numeric", month: "numeric", day: "numeric" },
    time: { timeZone, hour: "numeric", minute: "2-digit" },
    weekday: { timeZone, weekday: "long" },
    shortDateTime: { timeZone, weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" },
    longDateTime: { timeZone, month: "short", day: "numeric", year: "numeric", hour: "numeric", minute: "2-digit" },
  };
  if (tzOptsCache.size >= TZ_OPTS_CAP) {
    const oldest = tzOptsCache.keys().next().value;
    if (oldest !== undefined) tzOptsCache.delete(oldest);
  }
  tzOptsCache.set(timeZone, cached);
  return cached;
}

function defaultLocale(): string {
  const dtf = intl.DateTimeFormat();
  if (dtf !== lastDefaultDtf) {
    lastDefaultDtf = dtf;
    lastDefaultLocale = dtf.resolvedOptions().locale;
  }
  return lastDefaultLocale;
}

/// One turn's messages: its prompt's time, and its final answer's when it has one.
export type TurnTimes = { promptAt?: number; answerAt?: number };

/// Zero and absent times mean the event's timestamp is unknown.
export function hasTimestamp(at: number | undefined): at is number {
  return typeof at === "number" && at !== 0 && Number.isFinite(at) && Math.abs(Math.trunc(at)) <= MAX_DATE_MS;
}

/// Whether a line shows above `turn`, which follows `previous` (undefined for the first turn).
export function showsTimestamp(
  turn: TurnTimes,
  previous: TurnTimes | undefined,
  now: number,
  loadedFromStart: boolean,
): boolean {
  // The previous message is the previous turn's answer, or its prompt when it has none.
  const previousAnswer = previous && hasTimestamp(previous.answerAt) ? previous.answerAt : undefined;
  return (
    hasTimestamp(turn.promptAt) &&
    ((!previous && loadedFromStart && now - turn.promptAt > HOUR_MS) ||
      (previousAnswer !== undefined && turn.promptAt - previousAnswer > HOUR_MS))
  );
}

export type Clock = { now: number; timeZone?: string; locale?: string };

/// Calendar date of `ms` in `timeZone`, as a UTC day number.
function dayNumber(ms: number, opts: TzFormatOpts): number {
  const dtf = intl.DateTimeFormat("en-US", opts.dayParts);
  let byMs = dayNumberCache.get(dtf);
  if (byMs) {
    const cached = byMs.get(ms);
    if (cached !== undefined) return cached;
  } else {
    byMs = new Map();
    dayNumberCache.set(dtf, byMs);
  }
  const parts = dtf.formatToParts(ms);
  let year = NaN;
  let month = NaN;
  let day = NaN;
  for (let i = 0; i < parts.length; i += 1) {
    const entry = parts[i]!;
    if (entry.type === "year") year = Number(entry.value);
    else if (entry.type === "month") month = Number(entry.value);
    else if (entry.type === "day") day = Number(entry.value);
  }
  const value = Date.UTC(year, month - 1, day) / 864e5;
  if (byMs.size >= DAY_CACHE_CAP) {
    const oldest = byMs.keys().next().value;
    if (oldest !== undefined) byMs.delete(oldest);
  }
  byMs.set(ms, value);
  return value;
}

/// The line as text: "Sun, Sep 13 at 7:55 PM", "Yesterday 8:16 PM".
export function timestampText(ms: number, clock: Clock): string {
  const opts = formatOptsFor(clock.timeZone);
  const locale = clock.locale ?? defaultLocale();
  const days = Math.max(dayNumber(clock.now, opts) - dayNumber(ms, opts), 0);
  let date: string;
  if (days <= 1) {
    const relative = intl.RelativeTimeFormat(locale, RELATIVE_AUTO_OPTS).format(-days, "day");
    date = locale.startsWith("en") ? relative[0]!.toUpperCase() + relative.slice(1) : relative;
  } else if (days <= 7) {
    date = intl.DateTimeFormat(locale, opts.weekday).format(ms);
  } else {
    return intl.DateTimeFormat(locale, days <= 365 ? opts.shortDateTime : opts.longDateTime).format(ms);
  }
  const time = intl.DateTimeFormat(locale, opts.time).format(ms);
  return `${date} ${time}`;
}
