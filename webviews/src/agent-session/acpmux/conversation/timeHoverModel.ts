import { translate } from "../i18n";
import { textLinks } from "../chips/paths";
import { nextRelativeTime, nextReplyTime, relativeTime } from "./relativeTime";
import { intl } from "../../../ui/intl";

const DAY_MS = 86_400_000;
const TOKEN_START = "\uE000";
const TOKEN_END = "\uE001";
const ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})$/;
const CLOCK_TIME = "(?:[01]\\d|2[0-3]):[0-5]\\d(?::[0-5]\\d)?";
const MERIDIEM_TIME = "(?:1[0-2]|0?[1-9])(?::[0-5]\\d)?\\s?(?:[AaPp][Mm]|[AaPp]\\.[Mm]\\.)";
// Any written hour, for a time after a date ("Nov 7 3:22", "2026-11-07 15:04:30.5").
const DATED_TIME = `(?:${MERIDIEM_TIME}|(?:[01]?\\d|2[0-3]):[0-5]\\d(?::[0-5]\\d(?:\\.\\d+)?)?)`;
// Z, UTC or GMT (with an optional offset: "UTC+2"), or an offset: "+02:00", "+0200", "-0800". A
// minus offset with a colon is left out: "10:00-12:00" is a range, not 10:00 at UTC-12.
const ZONE =
  "(?:Z|\\s?(?:UTC|GMT)(?:[+-](?:1[0-4]|0?\\d)(?::?[0-5]\\d)?)?|\\s?\\+(?:1[0-4]|0\\d):?[0-5]\\d|\\s?-(?:1[0-2]|0\\d)[0-5]\\d)";
const MONTH =
  "(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|June?|July?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\\.?";
const MONTHS = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];
const DAY = "(?:3[01]|[12]\\d|0?[1-9])(?:st|nd|rd|th)?";
const DATE_GAP = "(?:,? at |,? )";
// The end of a time: not glued to a word, a path, a decimal or a further ":NN" ("foo.ts:12:30:",
// "12:30::1", "01:23:45:10"); a label colon ("14:40: build started") is fine.
const END = "(?![\\w/%]|:[\\w:]|\\.\\d)";
// In order, each tried first at its position: an ISO timestamp; a date and a time ("2026-11-07
// 15:04", "Nov 7, 2026 at 3:22 PM", "7 Nov 15:04"), in the person's zone unless it names one; a
// 12-hour time ("9pm", "9:30 a.m.", "8:36 AM UTC"); a 24-hour time anywhere in prose ("deploy
// finished 03:22", "15:04+02:00"), with the look-alikes NOT_CLOCK_BEFORE/AFTER name dropped
// after the match; and an hour with no leading zero ("at 3:22") only right after "at", "by",
// "around", "until" or "till", where it is a time and not a ratio, score or verse.
const DETECT = new RegExp(
  [
    "\\b\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}(?::\\d{2}(?:\\.\\d+)?)?(?:Z|[+-]\\d{2}:?\\d{2})\\b",
    `\\b\\d{4}-\\d{2}-\\d{2}(?:T|${DATE_GAP})${DATED_TIME}(?:${ZONE})?${END}`,
    `\\b${MONTH} ${DAY}(?:,? \\d{4})?${DATE_GAP}${DATED_TIME}(?:${ZONE})?${END}`,
    `\\b${DAY} ${MONTH}(?: \\d{4})?${DATE_GAP}${DATED_TIME}(?:${ZONE})?${END}`,
    `(?<![\\w.:])${MERIDIEM_TIME}(?:${ZONE})?(?!\\w)`,
    `(?<![\\w.:/+#$@])(?<!(?:^|\\D)-)${CLOCK_TIME}(?:${ZONE})?${END}`,
    `(?<=\\b(?:[Aa]t|[Bb]y|[Aa]round|[Uu]ntil|[Tt]ill) )[1-9]:[0-5]\\d(?:${ZONE})?${END}`,
  ].join("|"),
  "g",
);
// A time with no date or zone is dropped when its neighbors say it is a score, ratio, line:col,
// duration or verse: "won 21:15", "aspect ratio 16:10", "line 12:30", "took 01:23:45",
// "Psalm 23:10", "a 16:10 display", "12:30 left", "at 1:30 into the video".
const BARE_CLOCK = /^\d{1,2}:\d{2}(?::\d{2})?$/;
const NOT_CLOCK_BEFORE =
  /\b(?:won|lost|beat(?:s|en)?|scor(?:e|es|ed)|final|tied|drew|draw|leads?|led|trail(?:s|ed|ing)?|record|odds|ratio|aspect|vs\.?|versus|lines?|ln|col(?:umn)?|row|verses?|chapter|ch\.|took|takes|taking|elapsed|duration|runtime|lasted|lasts|length|uptime|spent|timer|stopwatch|countdown)(?:\s+(?:is|was|of|at|by|to|for))?[\s:=]*$/i;
const VERSE_BOOK =
  /\b(?:Genesis|Exodus|Leviticus|Numbers|Deuteronomy|Joshua|Judges|Ruth|Samuel|Kings|Chronicles|Ezra|Nehemiah|Esther|Job|Psalms?|Proverbs|Ecclesiastes|Isaiah|Jeremiah|Lamentations|Ezekiel|Daniel|Hosea|Joel|Amos|Obadiah|Jonah|Micah|Nahum|Habakkuk|Zephaniah|Haggai|Zechariah|Malachi|Matthew|Mark|Luke|John|Acts|Romans|Corinthians|Galatians|Ephesians|Philippians|Colossians|Thessalonians|Timothy|Titus|Philemon|Hebrews|James|Peter|Jude|Revelation)\s+$/;
const NOT_CLOCK_AFTER =
  /^\s*(?:elapsed|long|left|remaining|into|mark|runtime|duration|aspect|ratio|display|screen|monitor|widescreen|win|loss|victory|defeat|lead|odds|split|in (?:the )?(?:video|clip|recording|track|song)|of (?:video|footage|audio|runtime|playback))\b/i;
// A zone name it cannot place ("15:04 PST", "3:22 ET"): plain rather than read in the wrong zone.
const UNKNOWN_ZONE_AFTER = /^\s?[A-Z]{0,4}T\b/;
const DATED = new RegExp(
  `^(?:(?<isoYear>\\d{4})-(?<isoMonth>\\d{2})-(?<isoDay>\\d{2})(?:T|${DATE_GAP})|(?<month>${MONTH}) (?<monthDay>\\d{1,2})(?:st|nd|rd|th)?(?:,? (?<monthYear>\\d{4}))?${DATE_GAP}|(?<day>\\d{1,2})(?:st|nd|rd|th)? (?<dayMonth>${MONTH})(?: (?<dayYear>\\d{4}))?${DATE_GAP})(?<time>.+)$`,
);
const TIME_OF_DAY = new RegExp(
  `^(?:(?<hour>\\d{1,2}):(?<minute>\\d{2})(?::(?<second>\\d{2})(?<fraction>\\.\\d+)?)?(?:\\s?(?<half>[AaPp])\\.?[Mm]\\.?)?|(?<onlyHour>\\d{1,2})\\s?(?<onlyHalf>[AaPp])\\.?[Mm]\\.?)(?<zone>${ZONE})?$`,
);
const CLOCK_TIMES = new RegExp(CLOCK_TIME, "g");
// A list or range of clock times ("23:55 and 01:28 UTC", "23:55, 00:10 and 01:28 UTC",
// "23:55–01:28 UTC") shares the zone that follows its last time. Found by a linear scan over
// the clock times, not one nested pattern, so long runs of times cannot backtrack.
const CLOCK_TOKEN = new RegExp(`(?<![\\w.:])${CLOCK_TIME}(?![\\d:])`, "g");
const CLOCK_JOIN = /^(?:\s*,\s*(?:(?:and|or)\s+)?|\s+(?:and|or|to|through|until)\s+|\s*[\u2013\u2014-]\s*)$/;
const ISO_SPAN = /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?/g;
const CLOCK_ZONE = /^(?: UTC|Z)\b/;
// A clock time right after a date is that date's ("2026-11-07 15:04"), never part of a list.
const DATE_BEFORE = new RegExp(
  `(?:\\d{4}-\\d{2}-\\d{2}|\\b${MONTH} ${DAY}(?:,? \\d{4})?|\\b${DAY} ${MONTH}(?: \\d{4})?)${DATE_GAP}$`,
);
const MAX_JOIN = 12;
const ZONE_OFFSET_RE = /^(?:UTC|GMT)?([+-])(\d{1,2})(?::?(\d{2}))?$/;
const TRAILING_UNIT_DOT_RE = /\.(?=\s|$)/g;
const TIME_ONLY_OPTS: Intl.DateTimeFormatOptions = {
  hour: "numeric",
  minute: "2-digit",
  timeZoneName: "short",
};
const DATE_SAME_YEAR_OPTS: Intl.DateTimeFormatOptions = {
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "2-digit",
  timeZoneName: "short",
};
const DATE_WITH_YEAR_OPTS: Intl.DateTimeFormatOptions = {
  month: "short",
  day: "numeric",
  year: "numeric",
  hour: "numeric",
  minute: "2-digit",
  timeZoneName: "short",
};
const SHORT_RELATIVE_OPTS: Intl.RelativeTimeFormatOptions = { numeric: "always", style: "short" };
const SHORT_DURATION_OPTS: Record<"day" | "hour" | "minute", Intl.NumberFormatOptions> = {
  day: { style: "unit", unit: "day", unitDisplay: "short" },
  hour: { style: "unit", unit: "hour", unitDisplay: "short" },
  minute: { style: "unit", unit: "minute", unitDisplay: "short" },
};

const EMPTY_CLOCK_LISTS: readonly { start: number; end: number; plain?: boolean }[] = [];

/** Spans of two or more clock times joined by commas, "and", "to" or a dash, ending in a zone. */
function clockLists(text: string): readonly { start: number; end: number; plain?: boolean }[] {
  // A list needs at least two clock times, so at least two colons.
  const firstColon = text.indexOf(":");
  if (firstColon < 0 || text.indexOf(":", firstColon + 1) < 0) return EMPTY_CLOCK_LISTS;
  let lists: Array<{ start: number; end: number; plain?: boolean }> | undefined;
  let run: { start: number; end: number; count: number } | undefined;
  const close = () => {
    if (!run || run.count < 2) return;
    const zone = CLOCK_ZONE.exec(text.slice(run.end, run.end + 4));
    if (zone) {
      lists ??= [];
      lists.push({ start: run.start, end: run.end + zone[0].length });
    }
    // "23:55 and 01:28 PST": a zone it cannot place covers every time in the list; all stay plain.
    else if (UNKNOWN_ZONE_AFTER.test(text.slice(run.end, run.end + 6))) {
      lists ??= [];
      lists.push({ start: run.start, end: run.end, plain: true });
    }
  };
  // Clock-like pieces of an ISO timestamp ("T05:21", "-07:00") are not clock times themselves.
  let isoStarts: number[] | undefined;
  let isoEnds: number[] | undefined;
  if (text.includes("-") && text.includes("T")) {
    ISO_SPAN.lastIndex = 0;
    for (let m = ISO_SPAN.exec(text); m !== null; m = ISO_SPAN.exec(text)) {
      isoStarts ??= [];
      isoEnds ??= [];
      isoStarts.push(m.index);
      isoEnds.push(m.index + m[0].length);
    }
  }
  let isoAt = 0;
  CLOCK_TOKEN.lastIndex = 0;
  for (let match = CLOCK_TOKEN.exec(text); match !== null; match = CLOCK_TOKEN.exec(text)) {
    const start = match.index;
    if (isoEnds && isoStarts) {
      while (isoAt < isoEnds.length && isoEnds[isoAt]! <= start) isoAt += 1;
    }
    if (
      (isoStarts !== undefined && isoAt < isoStarts.length && start >= isoStarts[isoAt]!) ||
      DATE_BEFORE.test(text.slice(Math.max(0, start - 32), start))
    ) {
      close();
      run = undefined;
      continue;
    }
    const end = start + match[0].length;
    if (run && start - run.end <= MAX_JOIN && CLOCK_JOIN.test(text.slice(run.end, start))) {
      run.end = end;
      run.count += 1;
    } else {
      close();
      run = { start, end, count: 1 };
    }
  }
  close();
  return lists ?? EMPTY_CLOCK_LISTS;
}
const SHORT_UNITS: readonly (readonly ["day" | "hour" | "minute", number])[] = [
  ["day", 86_400_000],
  ["hour", 3_600_000],
  ["minute", 60_000],
];

function pickShortUnitIndex(ms: number): number {
  if (ms >= 86_400_000) return 0;
  if (ms >= 3_600_000) return 1;
  if (ms >= 60_000) return 2;
  return -1;
}

/** A marked time: its text, when it resolved to, and the message's own time it resolved from. */
export type TimeToken = { source: string; at: number; messageAt?: number };

// Every match of `DETECT` and `clockLists` contains either `\d:\d` (ISO, 24h, or H:MM) or
// `\d\s?[AaPp]\.?[Mm]` (12h meridiem). Avoiding bare `T`/`Z`/`:` skips prose sentences like
// "The ..." or "Note: ..." without running URL/link/regex scans.
const MAY_HAVE_TIME = /\d(?::\d|\s?[AaPp]\.?[Mm])/;
const TIME_TOKEN_RE = new RegExp(`${TOKEN_START}[^${TOKEN_END}]+${TOKEN_END}`, "g");

/** Fast charCode equivalent of `MAY_HAVE_TIME` (`/\d(?::\d|\s?[AaPp]\.?[Mm])/`). */
export function mayHaveTime(text: string): boolean {
  const len = text.length;
  for (let i = 0; i < len - 1; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) continue;
    let j = i + 1;
    let next = text.charCodeAt(j);
    if (next === 58) {
      if (j + 1 < len) {
        const d = text.charCodeAt(j + 1);
        if (d >= 48 && d <= 57) return true;
      }
      continue;
    }
    if (next === 32 || (next >= 9 && next <= 13)) {
      j += 1;
      if (j >= len) continue;
      next = text.charCodeAt(j);
    } else if (next >= 160) {
      return MAY_HAVE_TIME.test(text);
    }
    const lower = next | 32;
    if (lower !== 97 && lower !== 112) continue;
    j += 1;
    if (j >= len) continue;
    let after = text.charCodeAt(j);
    if (after === 46) {
      j += 1;
      if (j >= len) continue;
      after = text.charCodeAt(j);
    }
    if ((after | 32) === 109) return true;
  }
  return false;
}

/** Whether `text` contains an embedded time token produced by `decorateTimes`. */
export function hasTimeToken(text: string): boolean {
  return text.includes(TOKEN_START);
}

/** A UTC/ISO time embedded in rendered Markdown, represented without rescanning at render time. */
export function decorateTimes(text: string, messageAt?: number): string {
  if (!text || !mayHaveTime(text)) return text;
  if (!text.includes("`")) return decorateProse(text, messageAt);
  let out = "";
  let at = 0;
  while (at < text.length) {
    const tick = text.indexOf("`", at);
    if (tick < 0) break;
    const before = text.slice(at, tick);
    out += decorateProse(before, messageAt);
    let tickEnd = tick + 1;
    while (tickEnd < text.length && text.charCodeAt(tickEnd) === 96) tickEnd += 1;
    const run = text.slice(tick, tickEnd);
    const close = text.indexOf(run, tickEnd);
    if (close < 0) {
      out += text.slice(tick);
      return out;
    }
    const end = close + run.length;
    out += text.slice(tick, end);
    at = end;
  }
  return out + decorateProse(text.slice(at), messageAt);
}

function decorateProse(text: string, messageAt?: number): string {
  if (!text || !mayHaveTime(text)) return text;
  const links = textLinks(text);
  const dests = text.includes("](") ? markdownDestinations(text) : undefined;
  const totalRanges = links.length + (dests ? dests.length : 0);
  if (totalRanges === 0) return decorateProseSegment(text, messageAt);
  let ranges: { start: number; end: number }[];
  if (totalRanges === 1) {
    ranges = links.length === 1 ? [{ start: links[0]!.start, end: links[0]!.end }] : dests!;
  } else {
    const combined: { start: number; end: number }[] = [];
    for (let i = 0; i < links.length; i += 1) {
      const link = links[i]!;
      combined.push({ start: link.start, end: link.end });
    }
    if (dests) {
      for (let i = 0; i < dests.length; i += 1) combined.push(dests[i]!);
    }
    ranges = mergeRanges(combined);
  }
  let out = "";
  let from = 0;
  for (let i = 0; i < ranges.length; i += 1) {
    const range = ranges[i]!;
    if (range.start < from) continue;
    out += decorateProseSegment(text.slice(from, range.start), messageAt);
    out += text.slice(range.start, range.end);
    from = range.end;
  }
  return out + decorateProseSegment(text.slice(from), messageAt);
}

function mergeRanges(ranges: { start: number; end: number }[]): { start: number; end: number }[] {
  ranges.sort((a, b) => a.start - b.start || a.end - b.end);
  const merged: { start: number; end: number }[] = [];
  for (let i = 0; i < ranges.length; i += 1) {
    const range = ranges[i]!;
    const previous = merged.length > 0 ? merged[merged.length - 1]! : undefined;
    if (previous && range.start <= previous.end) previous.end = Math.max(previous.end, range.end);
    else merged.push({ start: range.start, end: range.end });
  }
  return merged;
}

/// Markdown's destination syntax also carries local paths, which `textLinks` intentionally does
/// not return when their extension or timestamp looks unlike a bare path. Preserve all balanced
/// destinations before inserting the parser's private time markers.
function markdownDestinations(text: string): { start: number; end: number }[] {
  const ranges: { start: number; end: number }[] = [];
  for (let marker = text.indexOf("]("); marker >= 0; marker = text.indexOf("](", marker + 2)) {
    const open = text.lastIndexOf("[", marker);
    if (open < 0) continue;
    const closeBracket = text.indexOf("]", open + 1);
    if (closeBracket >= 0 && closeBracket < marker) continue;
    let depth = 0;
    for (let at = marker + 2; at < text.length; at += 1) {
      const code = text.charCodeAt(at);
      if (code === 40) depth += 1;
      else if (code === 41) {
        if (depth === 0) {
          ranges.push({ start: marker + 2, end: at });
          break;
        }
        depth -= 1;
      }
    }
  }
  return ranges;
}

function decorateProseSegment(text: string, messageAt?: number): string {
  const lists = clockLists(text);
  if (lists.length === 0) return decorateSingles(text, messageAt);
  let out = "";
  let from = 0;
  for (let i = 0; i < lists.length; i += 1) {
    const list = lists[i]!;
    const encoded = list.plain
      ? text.slice(list.start, list.end)
      : encodeMatch(text.slice(list.start, list.end), messageAt);
    if (encoded === undefined) continue;
    out += decorateSingles(text.slice(from, list.start), messageAt);
    out += encoded;
    from = list.end;
  }
  return out + decorateSingles(text.slice(from), messageAt);
}

function decorateSingles(text: string, messageAt?: number): string {
  DETECT.lastIndex = 0;
  let out = "";
  let from = 0;
  for (let match = DETECT.exec(text); match !== null; match = DETECT.exec(text)) {
    const source = match[0]!;
    const idx = match.index;
    const lastCode = source.charCodeAt(source.length - 1);
    if (
      lastCode >= 48 &&
      lastCode <= 57 &&
      BARE_CLOCK.test(source) &&
      looksLikeNotAClock(text, idx, idx + source.length)
    ) {
      continue;
    }
    const resolved = resolveTimestamp(source, messageAt);
    if (resolved === undefined) continue;
    out += text.slice(from, idx) + encodeToken({ source, at: resolved, messageAt });
    from = idx + source.length;
  }
  return from ? out + text.slice(from) : text;
}

/** Whether the words around a bare "12:30" make it a score, ratio, line:col, duration or verse. */
function looksLikeNotAClock(text: string, start: number, end: number): boolean {
  const before = text.slice(Math.max(0, start - 32), start);
  const after = text.slice(end, end + 32);
  return (
    NOT_CLOCK_BEFORE.test(before) ||
    VERSE_BOOK.test(before) ||
    NOT_CLOCK_AFTER.test(after) ||
    UNKNOWN_ZONE_AFTER.test(after)
  );
}

function encodeMatch(source: string, messageAt?: number): string | undefined {
  if (!Number.isFinite(messageAt)) return undefined;
  const starts: number[] = [];
  const texts: string[] = [];
  CLOCK_TIMES.lastIndex = 0;
  for (let match = CLOCK_TIMES.exec(source); match !== null; match = CLOCK_TIMES.exec(source)) {
    starts.push(match.index);
    texts.push(match[0]);
  }
  const count = texts.length;
  // Walk back from the last time: it is the one nearest the message, and each earlier one is
  // the latest at or before the time that follows it.
  const resolved: number[] = [];
  let reference = messageAt!;
  for (let index = count - 1; index >= 0; index--) {
    const clock = parseClock(texts[index]!);
    reference = index === count - 1 ? nearestClock(clock, 0, reference) : latestClock(clock, reference);
    resolved[index] = reference;
  }
  let out = "";
  let from = 0;
  for (let index = 0; index < count; index += 1) {
    const start = starts[index]!;
    // The last time keeps the zone it shares with the rest ("01:28 UTC").
    const end = index === count - 1 ? source.length : start + texts[index]!.length;
    out +=
      source.slice(from, start) + encodeToken({ source: source.slice(start, end), at: resolved[index]!, messageAt });
    from = end;
  }
  return out;
}

/** Resolve one supported timestamp to epoch milliseconds. A time with no date is the occurrence
 *  nearest `messageAt`, within 12 hours either way: "08:36Z" written at 08:21Z is that day's,
 *  "23:50Z" written at 00:10Z the day before, "00:05Z" written at 23:55Z the day after. A date
 *  with no year is in the year nearest `messageAt`. An hour written with no leading zero, AM/PM
 *  or zone ("at 3:22") is whichever half of the day is nearer. */
export function resolveTimestamp(source: string, messageAt?: number): number | undefined {
  const c0 = source.charCodeAt(0);
  const isClockStart = c0 >= 48 && c0 <= 57 && (source.charCodeAt(1) === 58 || source.charCodeAt(2) === 58);
  if (!isClockStart && source.length >= 17 && source.charCodeAt(4) === 45 && ISO.test(source)) {
    const parsed = Date.parse(source);
    return Number.isFinite(parsed) ? parsed : undefined;
  }
  const dated = isClockStart ? null : DATED.exec(source);
  const time = parseTimeOfDay(dated ? dated.groups!.time! : source);
  if (!time) return undefined;
  if (dated) return resolveDated(dated.groups!, time, messageAt);
  if (!Number.isFinite(messageAt)) return undefined;
  const reference = messageAt!;
  const nearest = nearestClock(time.clock, time.zone, reference);
  if (!time.eitherHalf) return nearest;
  const later = nearestClock({ ...time.clock, hour: time.clock.hour + 12 }, time.zone, reference);
  const distance = Math.abs(later - reference) - Math.abs(nearest - reference);
  return distance < 0 || (distance === 0 && later < nearest) ? later : nearest;
}

type Clock = { hour: number; minute: number; second: number; ms?: number };
/** The person's own zone (the page's), or a fixed offset east of UTC in minutes (UTC is 0). */
type Zone = "local" | number;
type TimeOfDay = { clock: Clock; zone: Zone; eitherHalf: boolean };

function parseTimeOfDay(text: string): TimeOfDay | undefined {
  const match = text.match(TIME_OF_DAY);
  if (!match) return undefined;
  const { hour, minute, second, fraction, half, onlyHour, onlyHalf, zone } = match.groups!;
  const meridiem = half ?? onlyHalf;
  let h = Number(hour ?? onlyHour);
  if (meridiem) {
    if (h < 1 || h > 12) return undefined;
    h = (h % 12) + (meridiem.toLowerCase() === "p" ? 12 : 0);
  } else if (h > 23) return undefined;
  const parsedZone = parseZone(zone);
  if (parsedZone === undefined) return undefined;
  const clock = {
    hour: h,
    minute: Number(minute ?? 0),
    second: Number(second ?? 0),
    ms: fraction ? Math.round(Number(fraction) * 1000) : 0,
  };
  if (clock.minute > 59 || clock.second > 59) return undefined;
  const eitherHalf = !meridiem && parsedZone === "local" && hour !== undefined && hour.length === 1 && h >= 1;
  return { clock, zone: parsedZone, eitherHalf };
}

function parseZone(zone: string | undefined): Zone | undefined {
  const text = zone?.trim();
  if (!text) return "local";
  if (text === "Z" || text === "UTC" || text === "GMT") return 0;
  const offset = ZONE_OFFSET_RE.exec(text);
  if (!offset) return undefined;
  const minutes = Number(offset[2]) * 60 + Number(offset[3] ?? 0);
  return offset[1] === "-" ? -minutes : minutes;
}

function resolveDated(groups: Record<string, string | undefined>, time: TimeOfDay, messageAt?: number) {
  const monthName = groups.month ?? groups.dayMonth;
  const month = monthName ? MONTHS.indexOf(monthName.slice(0, 3).toLowerCase()) : Number(groups.isoMonth) - 1;
  const day = Number(groups.isoDay ?? groups.monthDay ?? groups.day);
  const year = groups.isoYear ?? groups.monthYear ?? groups.dayYear;
  const clock = time.clock;
  if (year) return atDate(Number(year), month, day, clock, time.zone);
  // No year: the one nearest the message ("Jan 2" written in November is next year's).
  if (!Number.isFinite(messageAt)) return undefined;
  const own = new Date(messageAt!).getFullYear();
  let best: number | undefined;
  for (let candidate = own - 1; candidate <= own + 1; candidate += 1) {
    const at = atDate(candidate, month, day, clock, time.zone);
    if (at !== undefined && (best === undefined || Math.abs(at - messageAt!) < Math.abs(best - messageAt!))) best = at;
  }
  return best;
}

/** `clock` on the calendar date `year`-`month`-`day` in `zone`; undefined for a date that does not exist. */
function atDate(year: number, month: number, day: number, clock: Clock, zone: Zone): number | undefined {
  if (month < 0 || month > 11) return undefined;
  if (zone === "local") {
    const at = new Date(year, month, day, clock.hour, clock.minute, clock.second, clock.ms ?? 0);
    return at.getMonth() === month && at.getDate() === day ? at.getTime() : undefined;
  }
  const at = Date.UTC(year, month, day, clock.hour, clock.minute, clock.second, clock.ms ?? 0);
  const check = new Date(at);
  return check.getUTCMonth() === month && check.getUTCDate() === day ? at - zone * 60_000 : undefined;
}

function parseClock(time: string): Clock {
  const c1 = time.indexOf(":");
  const c2 = time.indexOf(":", c1 + 1);
  const hour = Number(time.slice(0, c1));
  if (c2 < 0) return { hour, minute: Number(time.slice(c1 + 1)), second: 0 };
  return { hour, minute: Number(time.slice(c1 + 1, c2)), second: Number(time.slice(c2 + 1)) };
}

/** `clock` on `reference`'s calendar day in `zone`, moved by `shift` days. */
function onDay(clock: Clock, zone: Zone, reference: number, shift: number): number {
  if (zone === "local") {
    const day = new Date(reference);
    return new Date(
      day.getFullYear(),
      day.getMonth(),
      day.getDate() + shift,
      clock.hour,
      clock.minute,
      clock.second,
      clock.ms ?? 0,
    ).getTime();
  }
  const day = new Date(reference + zone * 60_000);
  return (
    Date.UTC(
      day.getUTCFullYear(),
      day.getUTCMonth(),
      day.getUTCDate() + shift,
      clock.hour,
      clock.minute,
      clock.second,
      clock.ms ?? 0,
    ) -
    zone * 60_000
  );
}

/** The occurrence of `clock` nearest `reference`; exactly 12 hours either way reads as the earlier. */
function nearestClock(clock: Clock, zone: Zone, reference: number): number {
  let best = onDay(clock, zone, reference, 0);
  let bestDistance = Math.abs(best - reference);
  for (let shift = -1; shift <= 1; shift += 2) {
    const candidate = onDay(clock, zone, reference, shift);
    const distance = Math.abs(candidate - reference);
    if (distance < bestDistance || (distance === bestDistance && candidate < best)) {
      best = candidate;
      bestDistance = distance;
    }
  }
  return best;
}

/** The latest UTC occurrence of `clock` at or before `reference` (an earlier time in a list). */
function latestClock(clock: Clock, reference: number): number {
  const resolved = onDay(clock, 0, reference, 0);
  return resolved > reference ? resolved - DAY_MS : resolved;
}

function encodeToken(token: TimeToken): string {
  const message = Number.isFinite(token.messageAt) ? `|${token.messageAt}` : "";
  return `${TOKEN_START}${encodeURIComponent(token.source)}|${token.at}${message}${TOKEN_END}`;
}

const TIME_TOKEN_EXACT_RE = new RegExp(`^${TOKEN_START}([^|]+)\\|(-?\\d+)(?:\\|(-?\\d+))?${TOKEN_END}$`);

function decodeToken(value: string): TimeToken | undefined {
  const match = TIME_TOKEN_EXACT_RE.exec(value);
  if (!match) return undefined;
  try {
    const source = decodeURIComponent(match[1]!);
    const at = Number(match[2]);
    if (!Number.isFinite(at)) return undefined;
    return match[3] === undefined ? { source, at } : { source, at, messageAt: Number(match[3]) };
  } catch {
    return undefined;
  }
}

/** Split parser-created tokens from prose before link and mention processing. */
export function splitTimeTokens(text: string): Array<string | TimeToken> {
  if (!text.includes(TOKEN_START)) return [text];
  const out: Array<string | TimeToken> = [];
  let from = 0;
  TIME_TOKEN_RE.lastIndex = 0;
  for (let match = TIME_TOKEN_RE.exec(text); match !== null; match = TIME_TOKEN_RE.exec(text)) {
    if (match.index > from) out.push(text.slice(from, match.index));
    const decoded = decodeToken(match[0]!);
    if (decoded) out.push(decoded);
    else out.push(match[0]!);
    from = match.index + match[0]!.length;
  }
  if (from < text.length) out.push(text.slice(from));
  return out.length ? out : [text];
}

/** How a hover names its date (timeHoverDate.experiment.ts). */
export type TimeHoverDate = "date" | "other-day" | "time";

function sameLocalDayDates(da: Date, db: Date): boolean {
  const ay = da.getFullYear();
  const by = db.getFullYear();
  if (Number.isNaN(ay) && Number.isNaN(by)) return true;
  return ay === by && da.getMonth() === db.getMonth() && da.getDate() === db.getDate();
}

/** "Nov 7, 3:14 PM PST" (the year only when it is not `now`'s), or "3:14 PM PST" with no date. */
function localTime(at: number, now: number, date: TimeHoverDate, locale?: string): string {
  const da = new Date(at);
  const db = new Date(now);
  const withDate = date === "date" || (date === "other-day" && !sameLocalDayDates(da, db));
  const fields = !withDate
    ? TIME_ONLY_OPTS
    : da.getFullYear() === db.getFullYear()
      ? DATE_SAME_YEAR_OPTS
      : DATE_WITH_YEAR_OPTS;
  try {
    return intl.DateTimeFormat(locale, fields).format(at);
  } catch {
    return intl.DateTimeFormat(undefined, fields).format(at);
  }
}

/** A count in the largest short unit `ms` reaches: `-1` reads "15 min ago", `1` "in 15 min". */
function shortRelative(ms: number, sign: 1 | -1, locale?: string): string {
  const unitIdx = pickShortUnitIndex(ms);
  const [unit, size] = SHORT_UNITS[unitIdx < 0 ? 2 : unitIdx]!;
  const count = Math.max(1, Math.round(ms / size));
  try {
    return intl
      .RelativeTimeFormat(locale, SHORT_RELATIVE_OPTS)
      .format(sign * count, unit)
      .replace(TRAILING_UNIT_DOT_RE, "");
  } catch {
    return intl
      .RelativeTimeFormat(undefined, SHORT_RELATIVE_OPTS)
      .format(sign * count, unit)
      .replace(TRAILING_UNIT_DOT_RE, "");
  }
}

/** A length of time in the largest short unit it reaches ("15 min", "3 hr", "1 day"). */
function shortDuration(ms: number, locale?: string): string {
  const unitIdx = pickShortUnitIndex(ms);
  const [unit, size] = SHORT_UNITS[unitIdx < 0 ? 2 : unitIdx]!;
  const count = Math.max(1, Math.round(ms / size));
  const opts = SHORT_DURATION_OPTS[unit];
  try {
    return intl.NumberFormat(locale, opts).format(count);
  } catch {
    return intl.NumberFormat(undefined, opts).format(count);
  }
}

/** How a time the message pointed ahead to reads once it has passed (timeHoverWording.experiment.ts). */
export type TimeHoverWording = "message" | "now" | "both";

/** Whether `at` is a minute or more after the message it was written in. */
function afterMessage(at: number, messageAt?: number): messageAt is number {
  return messageAt !== undefined && Number.isFinite(messageAt) && at - messageAt >= 60_000;
}

/** The compact local time and age shown by a timestamp's hover tooltip: "12:36 AM PST, in 15 min"
 *  while it is ahead; once it has passed, "15 min after this message" for a time the message
 *  pointed ahead to, and "15 min ago" for one before it. */
export function timestampHoverLabel(
  at: number,
  now: number,
  locale?: string,
  messageAt?: number,
  wording: TimeHoverWording = "message",
  date: TimeHoverDate = "date",
): string {
  const local = localTime(at, now, date, locale);
  if (at - now >= 60_000) return `${local}, ${shortRelative(at - now, 1, locale)}`;
  const age = Math.max(0, now - at);
  const ago = age < 60_000 ? relativeTime(at, now, locale) : shortRelative(age, -1, locale);
  if (wording === "now" || !afterMessage(at, messageAt)) return `${local}, ${ago}`;
  const after = translate("transcript.timeAfterMessage", { duration: shortDuration(at - messageAt, locale) }, locale);
  return wording === "both" ? `${local}, ${ago}, ${after}` : `${local}, ${after}`;
}

/** First shared minute where the tooltip or accessible age changes. Its source token is static. */
export function nextTimestampHover(
  at: number,
  now: number,
  messageAt?: number,
  wording: TimeHoverWording = "message",
  date: TimeHoverDate = "date",
): number {
  if (!Number.isFinite(at)) return Infinity;
  const age = nextAgeChange(at, now, messageAt, wording);
  if (date === "time") return age;
  // The date's year appears or drops at a new year; "other-day" also changes at local midnight.
  const year = nextReplyTime(at, now);
  if (date === "date") return Math.min(age, year);
  const midnight = new Date(now);
  return Math.min(age, year, new Date(midnight.getFullYear(), midnight.getMonth(), midnight.getDate() + 1).getTime());
}

function nextAgeChange(at: number, now: number, messageAt: number | undefined, wording: TimeHoverWording): number {
  const ahead = at - now;
  if (ahead >= 60_000) {
    // "in N unit" changes when the rounded count drops, at the switch to a smaller unit, and
    // when the time arrives (then it reads as passed).
    const index = pickShortUnitIndex(ahead);
    const size = SHORT_UNITS[index]![1];
    const count = Math.round(ahead / size);
    const threshold = count >= 2 ? (count - 0.5) * size : size;
    // The minute clock reads `now` floored to its minute; the label changes at the first minute
    // where `at - now` falls below the threshold (one minute ahead reads as passed).
    const change = at - threshold + 1;
    return Math.max(now + 60_000, Math.ceil(change / 60_000) * 60_000);
  }
  // A passed time the message pointed ahead to reads "N after this message": it never changes.
  if (wording === "message" && afterMessage(at, messageAt)) return Infinity;
  const age = Math.max(0, now - at);
  // Below one raw minute the tooltip uses relativeTime, whose rounded seconds can already say
  // "1 minute ago". Preserve that first update, and the switch to the short unit at 60 seconds.
  if (age < 60_000) return Math.min(nextRelativeTime(at, now), Math.ceil((at + 60_000) / 60_000) * 60_000);
  const index = pickShortUnitIndex(age);
  const size = index < 0 ? 60_000 : SHORT_UNITS[index][1];
  const nextCount = index < 0 ? 60_000 : (Math.round(age / size) + 0.5) * size;
  const nextUnit = index > 0 ? SHORT_UNITS[index - 1][1] : Infinity;
  return Math.max(now + 60_000, Math.ceil((at + Math.min(nextCount, nextUnit)) / 60_000) * 60_000);
}
