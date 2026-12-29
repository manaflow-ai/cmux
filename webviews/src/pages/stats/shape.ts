// Pure shaping for the Stats page: durations and counts in the person's language (Intl, so no
// plural strings), the heatmap grid and the hour bars. The page and its tests share these.
import type { DayStats, StatsSummary } from "./types";
import { intl } from "../../ui/intl";

const DAY_MS = 86_400_000;
const UNIT_HOUR_OPTS: Intl.NumberFormatOptions = { style: "unit", unit: "hour", unitDisplay: "narrow" };
const UNIT_MINUTE_OPTS: Intl.NumberFormatOptions = { style: "unit", unit: "minute", unitDisplay: "narrow" };
const UNIT_SECOND_OPTS: Intl.NumberFormatOptions = { style: "unit", unit: "second", unitDisplay: "narrow" };
const UNIT_DAY_OPTS: Intl.NumberFormatOptions = { style: "unit", unit: "day", unitDisplay: "long" };
const DAY_FORMAT_OPTS: Intl.DateTimeFormatOptions = {
  weekday: "short",
  month: "short",
  day: "numeric",
  timeZone: "UTC",
};
const STRIP_DAY_OPTS: Intl.DateTimeFormatOptions = { day: "numeric", timeZone: "UTC" };
const STRIP_WEEKDAY_OPTS: Intl.DateTimeFormatOptions = { weekday: "short", timeZone: "UTC" };
const HOUR_FORMAT_OPTS: Intl.DateTimeFormatOptions = { hour: "numeric", timeZone: "UTC" };

function parseUtcIsoDay(day: string): number {
  if (day.length === 10 && day.charCodeAt(4) === 45 && day.charCodeAt(7) === 45) {
    const y0 = day.charCodeAt(0) - 48;
    const y1 = day.charCodeAt(1) - 48;
    const y2 = day.charCodeAt(2) - 48;
    const y3 = day.charCodeAt(3) - 48;
    const m0 = day.charCodeAt(5) - 48;
    const m1 = day.charCodeAt(6) - 48;
    const d0 = day.charCodeAt(8) - 48;
    const d1 = day.charCodeAt(9) - 48;
    if (
      y0 >= 0 &&
      y0 <= 9 &&
      y1 >= 0 &&
      y1 <= 9 &&
      y2 >= 0 &&
      y2 <= 9 &&
      y3 >= 0 &&
      y3 <= 9 &&
      m0 >= 0 &&
      m0 <= 9 &&
      m1 >= 0 &&
      m1 <= 9 &&
      d0 >= 0 &&
      d0 <= 9 &&
      d1 >= 0 &&
      d1 <= 9
    ) {
      const year = y0 * 1000 + y1 * 100 + y2 * 10 + y3;
      const month = m0 * 10 + m1;
      const date = d0 * 10 + d1;
      if (month >= 1 && month <= 12 && date >= 1 && date <= 31) {
        return Date.UTC(year, month - 1, date);
      }
    }
  }
  return Date.parse(`${day}T00:00:00Z`);
}

export function formatCount(value: number, language: string): string {
  return intl.NumberFormat(language).format(value);
}

/** `3h 20m`, `45m`, `0m` in the person's language. */
export function formatDuration(ms: number, language: string): string {
  const minutes = Math.round(ms / 60_000);
  const hours = Math.floor(minutes / 60);
  const rest = minutes % 60;
  if (hours === 0) return intl.NumberFormat(language, UNIT_MINUTE_OPTS).format(rest);
  const h = intl.NumberFormat(language, UNIT_HOUR_OPTS).format(hours);
  return rest === 0 ? h : `${h} ${intl.NumberFormat(language, UNIT_MINUTE_OPTS).format(rest)}`;
}

/** A permission wait: `12s`, `4m 5s` under ten minutes, else as `formatDuration`. */
export function formatWait(ms: number, language: string): string {
  const total = Math.round(ms / 1000);
  if (total >= 600) return formatDuration(ms, language);
  const minutes = Math.floor(total / 60);
  const seconds = total % 60;
  if (minutes === 0) return intl.NumberFormat(language, UNIT_SECOND_OPTS).format(seconds);
  const m = intl.NumberFormat(language, UNIT_MINUTE_OPTS).format(minutes);
  return seconds === 0 ? m : `${m} ${intl.NumberFormat(language, UNIT_SECOND_OPTS).format(seconds)}`;
}

/** One row of the Attention section: a wait in ms, a count, or a ratio. */
export type AttentionRow =
  | { key: string; wait: number }
  | { key: string; count: number }
  | { key: string; ratio: number };

/**
 * The Attention rows the summary has data for: waits only once a question was answered, the
 * counts only when acpmux sent them (an older one does not), steers per turn once a turn ran.
 */
export function attentionRows(summary: StatsSummary): AttentionRow[] {
  const rows: AttentionRow[] = [];
  const answered = summary.permissionAnswered;
  if (answered !== undefined && answered > 0) {
    if (summary.permissionWaitMs !== undefined) {
      rows.push({ key: "stats.attention.averageWait", wait: summary.permissionWaitMs / answered });
    }
    if (summary.permissionWaitMaxMs !== undefined) {
      rows.push({ key: "stats.attention.longestWait", wait: summary.permissionWaitMaxMs });
    }
  }
  if (answered !== undefined) rows.push({ key: "stats.attention.answered", count: answered });
  if (summary.permissionUnanswered !== undefined) {
    rows.push({ key: "stats.attention.unanswered", count: summary.permissionUnanswered });
  }
  if (summary.limitErrors !== undefined) rows.push({ key: "stats.attention.limitErrors", count: summary.limitErrors });
  if (summary.turns > 0) rows.push({ key: "stats.attention.steersPerTurn", ratio: summary.steers / summary.turns });
  return rows;
}

/** `5 days` in the person's language. */
export function formatDays(days: number, language: string): string {
  return intl.NumberFormat(language, UNIT_DAY_OPTS).format(days);
}

/** `Mon, Oct 12` for a `YYYY-MM-DD` day, in the person's language. */
export function formatDay(day: string, language: string): string {
  return intl.DateTimeFormat(language, DAY_FORMAT_OPTS).format(parseUtcIsoDay(day));
}

/**
 * A day strip's label under `day`: the weekday over a week; over a month the day of the month on
 * today and every seventh day before it (`fromEnd` counts back from today), else none.
 */
export function stripLabel(day: string, fromEnd: number, rangeDays: number, language: string): string {
  if (rangeDays > 7 && fromEnd % 7 !== 0) return "";
  return intl.DateTimeFormat(language, rangeDays > 7 ? STRIP_DAY_OPTS : STRIP_WEEKDAY_OPTS).format(parseUtcIsoDay(day));
}

/** `1 PM` or `13 Uhr` for an hour of the day, in the person's language. */
export function formatHour(hour: number, language: string): string {
  return intl.DateTimeFormat(language, HOUR_FORMAT_OPTS).format(Date.UTC(2026, 0, 1, hour));
}

export interface HeatCell {
  /** `YYYY-MM-DD`; absent for the padding before the first day. */
  day?: string;
  workingMs: number;
  turns: number;
  /** 0 (none) to 4 (busiest). */
  level: number;
}

/** The person's day number for a unix ms instant at their offset. */
const localDay = (at: number, offsetMinutes: number) => Math.floor((at + offsetMinutes * 60_000) / DAY_MS);

function isoDay(day: number): string {
  // Howard Hinnant's civil-from-days algorithm: exact Gregorian YYYY-MM-DD for years 0000..9999.
  const z = day + 719468;
  const era = Math.floor(z / 146097);
  const doe = z - era * 146097;
  const yoe = Math.floor((doe - Math.floor(doe / 1460) + Math.floor(doe / 36524) - Math.floor(doe / 146096)) / 365);
  const y = yoe + era * 400;
  const doy = doe - (365 * yoe + Math.floor(yoe / 4) - Math.floor(yoe / 100));
  const mp = Math.floor((5 * doy + 2) / 153);
  const d = doy - Math.floor((153 * mp + 2) / 5) + 1;
  const m = mp + (mp < 10 ? 3 : -9);
  const year = y + (m <= 2 ? 1 : 0);
  if (year < 0 || year > 9999) return new Date(day * DAY_MS).toISOString().slice(0, 10);
  const ys = year < 1000 ? String(year).padStart(4, "0") : String(year);
  const ms = m < 10 ? `0${m}` : String(m);
  const ds = d < 10 ? `0${d}` : String(d);
  return `${ys}-${ms}-${ds}`;
}

/**
 * `rangeDays` cells ending on the person's today, column by column (a column is a week, Sunday
 * first), with empty padding before the first day so weekdays line up in rows.
 */
export function heatmap(days: DayStats[], until: number, offsetMinutes: number, rangeDays: number): HeatCell[] {
  const today = localDay(until, offsetMinutes);
  const first = today - rangeDays + 1;
  const byDay = new Map<string, DayStats>();
  for (let i = 0; i < days.length; i += 1) {
    const entry = days[i]!;
    byDay.set(entry.day, entry);
  }
  // 1970-01-01 was a Thursday: day 0 sits in row 4.
  const padding = (((first + 4) % 7) + 7) % 7;
  const cells: HeatCell[] = [];
  for (let i = 0; i < padding; i += 1) cells.push({ workingMs: 0, turns: 0, level: 0 });
  // Only drawn days set the scale: acpmux's range starts at an instant, so it can carry the
  // partial day before the first drawn one.
  let max = 0;
  for (let day = first; day <= today; day += 1) {
    const key = isoDay(day);
    const entry = byDay.get(key);
    const workingMs = entry?.workingMs ?? 0;
    if (workingMs > max) max = workingMs;
    cells.push({ day: key, workingMs, turns: entry?.turns ?? 0, level: 0 });
  }
  if (max > 0) {
    for (let i = padding; i < cells.length; i += 1) {
      const cell = cells[i]!;
      if (cell.workingMs > 0) cell.level = Math.max(1, Math.ceil((4 * cell.workingMs) / max));
    }
  }
  return cells;
}

/** Each hour's share of the busiest hour, 0 to 1. */
export function hourShares(hours: number[]): number[] {
  let max = 0;
  for (let i = 0; i < hours.length; i += 1) {
    const value = hours[i]!;
    if (value > max) max = value;
  }
  const shares: number[] = [];
  for (let hour = 0; hour < 24; hour += 1) {
    shares.push(max > 0 ? (hours[hour] ?? 0) / max : 0);
  }
  return shares;
}

/** The usage-pattern families the page shows, in order, with their title keys. */
export const USAGE_FAMILIES = [
  ["agent-chat", "stats.usage.family.agentChats"],
  ["agent-prompt", "stats.usage.family.agentPrompts"],
  ["tokens", "stats.usage.family.tokens"],
  ["layout", "stats.usage.family.layouts"],
  ["command", "stats.usage.family.commands"],
  ["operation", "stats.usage.family.operations"],
  ["connection", "stats.usage.family.connections"],
  ["acpmux-connection", "stats.usage.family.agentConnections"],
  ["machine", "stats.usage.family.machines"],
  ["client", "stats.usage.family.clients"],
] as const;

export interface UsageGroup {
  family: string;
  titleKey: string;
  total: number;
  distinct: number;
  /** The top rows, highest first; a paired machine shows no key (it is an opaque stand-in). */
  rows: { key: string; count: number }[];
}

/** The families with counts, each with its `limit` highest keys (ties by name). */
export function usageGroups(counts: Record<string, Record<string, number>>, limit = 8): UsageGroup[] {
  const groups: UsageGroup[] = [];
  let collator: Intl.Collator | undefined;
  for (let i = 0; i < USAGE_FAMILIES.length; i += 1) {
    const [family, titleKey] = USAGE_FAMILIES[i]!;
    const keys = counts[family];
    if (!keys) continue;
    let total = 0;
    let distinct = 0;
    const maxRows = family !== "machine" && limit > 0 ? Math.floor(limit) : 0;
    const top: { key: string; count: number }[] = [];
    for (const key in keys) {
      if (!Object.hasOwn(keys, key)) continue;
      const count = keys[key]!;
      if (!(count > 0)) continue;
      total += count;
      distinct += 1;
      if (maxRows === 0) continue;
      if (top.length === maxRows) {
        const last = top[maxRows - 1]!;
        if (count < last.count) continue;
        if (count === last.count) {
          if (!collator) collator = intl.Collator();
          if (collator.compare(key, last.key) >= 0) continue;
        }
      }
      let at = top.length === maxRows ? maxRows - 1 : top.length;
      while (at > 0) {
        const prev = top[at - 1]!;
        if (count < prev.count) break;
        if (count === prev.count) {
          if (!collator) collator = intl.Collator();
          if (collator.compare(key, prev.key) >= 0) break;
        }
        top[at] = prev;
        at -= 1;
      }
      top[at] = { key, count };
    }
    if (distinct === 0) continue;
    groups.push({
      family,
      titleKey,
      total,
      distinct,
      rows: top,
    });
  }
  return groups;
}
