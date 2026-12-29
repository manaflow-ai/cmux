// Pure shaping for the Chief Usage page: dollars, token counts, percents and durations in the
// person's language (Intl, so no plural strings), bucket labels, and the chart geometry (stacked
// bars, lines, bands). The page, its gallery designs and its tests share these.
import type { UsageBucket, UsagePoint, UsageTokens } from "./types";
import { intl } from "../../ui/intl";

/** The four token kinds, bottom of the stack first. */
export const TOKEN_KINDS = ["input", "cache_read", "cache_write", "output"] as const;
export type TokenKind = (typeof TOKEN_KINDS)[number];

export const tokenTotal = (row: UsageTokens) => row.input + row.output + row.cache_read + row.cache_write;

const USD_TINY_OPTS: Intl.NumberFormatOptions = {
  style: "currency",
  currency: "USD",
  maximumSignificantDigits: 2,
};
const USD_WHOLE_OPTS: Intl.NumberFormatOptions = {
  style: "currency",
  currency: "USD",
  maximumFractionDigits: 0,
};
const USD_CENTS_OPTS: Intl.NumberFormatOptions = {
  style: "currency",
  currency: "USD",
  minimumFractionDigits: 2,
  maximumFractionDigits: 2,
};
const TOKENS_OPTS: Intl.NumberFormatOptions = { notation: "compact", maximumFractionDigits: 1 };
const PERCENT_OPTS: Intl.NumberFormatOptions = { style: "percent", maximumFractionDigits: 1 };
const MS_OPTS: Intl.NumberFormatOptions = {
  style: "unit",
  unit: "millisecond",
  unitDisplay: "narrow",
  maximumFractionDigits: 0,
};
const SEC_0_OPTS: Intl.NumberFormatOptions = {
  style: "unit",
  unit: "second",
  unitDisplay: "narrow",
  maximumFractionDigits: 0,
};
const SEC_1_OPTS: Intl.NumberFormatOptions = {
  style: "unit",
  unit: "second",
  unitDisplay: "narrow",
  maximumFractionDigits: 1,
};
const MIN_OPTS: Intl.NumberFormatOptions = {
  style: "unit",
  unit: "minute",
  unitDisplay: "narrow",
  maximumFractionDigits: 0,
};

const LABEL_HOUR_OPTS: Intl.DateTimeFormatOptions = { hour: "numeric" };
const LABEL_MONTH_OPTS: Intl.DateTimeFormatOptions = { month: "short", year: "2-digit" };
const LABEL_DAY_OPTS: Intl.DateTimeFormatOptions = { month: "short", day: "numeric" };
const TITLE_HOUR_OPTS: Intl.DateTimeFormatOptions = {
  weekday: "short",
  month: "short",
  day: "numeric",
  hour: "numeric",
};
const TITLE_MONTH_OPTS: Intl.DateTimeFormatOptions = { month: "long", year: "numeric" };
const TITLE_DAY_OPTS: Intl.DateTimeFormatOptions = { weekday: "short", month: "short", day: "numeric" };
const WHEN_OPTS: Intl.DateTimeFormatOptions = {
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "2-digit",
};

interface NumberFormatBundle {
  usdTiny?: Intl.NumberFormat;
  usdWhole?: Intl.NumberFormat;
  usdCents?: Intl.NumberFormat;
  tokens?: Intl.NumberFormat;
  count?: Intl.NumberFormat;
  percent?: Intl.NumberFormat;
  ms?: Intl.NumberFormat;
  sec0?: Intl.NumberFormat;
  sec1?: Intl.NumberFormat;
  min?: Intl.NumberFormat;
}

interface DateFormatBundle {
  labelHour?: Intl.DateTimeFormat;
  labelMonth?: Intl.DateTimeFormat;
  labelDay?: Intl.DateTimeFormat;
  titleHour?: Intl.DateTimeFormat;
  titleMonth?: Intl.DateTimeFormat;
  titleDay?: Intl.DateTimeFormat;
  when?: Intl.DateTimeFormat;
}

const FORMATTER_LIMIT = 32;
const DATE_EPOCH_MS = 60_000;
const numberBundles = new Map<string, NumberFormatBundle>();
const explicitDateBundles = new Map<string, DateFormatBundle>();
const defaultDateBundles = new Map<string, DateFormatBundle>();
let defaultDateEpoch = 0;

function numberBundle(language: string): NumberFormatBundle {
  let bundle = numberBundles.get(language);
  if (!bundle) {
    if (numberBundles.size >= FORMATTER_LIMIT) numberBundles.clear();
    bundle = {};
    numberBundles.set(language, bundle);
  }
  return bundle;
}

function dateBundle(language: string, timeZone: string | undefined): DateFormatBundle {
  if (timeZone !== undefined) {
    const key = `${language}\u0000${timeZone}`;
    let bundle = explicitDateBundles.get(key);
    if (!bundle) {
      if (explicitDateBundles.size >= FORMATTER_LIMIT) explicitDateBundles.clear();
      bundle = {};
      explicitDateBundles.set(key, bundle);
    }
    return bundle;
  }
  const now = Date.now();
  if (now - defaultDateEpoch >= DATE_EPOCH_MS) {
    if (defaultDateBundles.size > 0) defaultDateBundles.clear();
    defaultDateEpoch = now;
  }
  let bundle = defaultDateBundles.get(language);
  if (!bundle) {
    if (defaultDateBundles.size >= FORMATTER_LIMIT) defaultDateBundles.clear();
    bundle = {};
    defaultDateBundles.set(language, bundle);
  }
  return bundle;
}

/** `$41.20`, `$1,234`, `$0.0042`: cents under $100, whole dollars above, two significant digits under a cent. */
export function formatUSD(value: number, language: string): string {
  const bundle = numberBundle(language);
  if (value > 0 && value < 0.01) {
    return (bundle.usdTiny ??= intl.NumberFormat(language, USD_TINY_OPTS)).format(value);
  }
  if (value >= 100) {
    return (bundle.usdWhole ??= intl.NumberFormat(language, USD_WHOLE_OPTS)).format(value);
  }
  return (bundle.usdCents ??= intl.NumberFormat(language, USD_CENTS_OPTS)).format(value);
}

/** `1.2M`, `845K`, `912` in the person's language. */
export function formatTokens(value: number, language: string): string {
  const bundle = numberBundle(language);
  return (bundle.tokens ??= intl.NumberFormat(language, TOKENS_OPTS)).format(value);
}

export function formatCount(value: number, language: string): string {
  const bundle = numberBundle(language);
  return (bundle.count ??= intl.NumberFormat(language)).format(value);
}

/** `93.4%`; an en dash when there is no value (no prompt tokens). */
export function formatPercent(value: number | null | undefined, language: string): string {
  if (value === null || value === undefined) return "–";
  const bundle = numberBundle(language);
  return (bundle.percent ??= intl.NumberFormat(language, PERCENT_OPTS)).format(value);
}

/** `850ms`, `6.1s`, `1m 5s`; an en dash when no turn ran. */
export function formatMs(ms: number | null | undefined, language: string): string {
  if (ms === null || ms === undefined) return "–";
  const bundle = numberBundle(language);
  if (ms < 1_000) return (bundle.ms ??= intl.NumberFormat(language, MS_OPTS)).format(Math.round(ms));
  if (ms < 60_000) {
    const fmt =
      ms < 10_000
        ? (bundle.sec1 ??= intl.NumberFormat(language, SEC_1_OPTS))
        : (bundle.sec0 ??= intl.NumberFormat(language, SEC_0_OPTS));
    return fmt.format(ms / 1_000);
  }
  const seconds = Math.round(ms / 1_000);
  const minutes = Math.floor(seconds / 60);
  const rest = seconds % 60;
  const minStr = (bundle.min ??= intl.NumberFormat(language, MIN_OPTS)).format(minutes);
  return rest === 0 ? minStr : `${minStr} ${(bundle.sec0 ??= intl.NumberFormat(language, SEC_0_OPTS)).format(rest)}`;
}

/** The short axis label of a bucket starting at `t`: `14`, `Oct 19`, `Oct '26`. */
export function bucketLabel(t: number, bucket: UsageBucket, language: string, timeZone?: string): string {
  const bundle = dateBundle(language, timeZone);
  if (bucket === "hour") {
    return (bundle.labelHour ??= intl.DateTimeFormat(
      language,
      timeZone === undefined ? LABEL_HOUR_OPTS : { ...LABEL_HOUR_OPTS, timeZone },
    )).format(t);
  }
  if (bucket === "month") {
    return (bundle.labelMonth ??= intl.DateTimeFormat(
      language,
      timeZone === undefined ? LABEL_MONTH_OPTS : { ...LABEL_MONTH_OPTS, timeZone },
    )).format(t);
  }
  return (bundle.labelDay ??= intl.DateTimeFormat(
    language,
    timeZone === undefined ? LABEL_DAY_OPTS : { ...LABEL_DAY_OPTS, timeZone },
  )).format(t);
}

/** The tooltip title of a bucket: `Mon, Oct 19, 2 PM`, `Mon, Oct 19`, `October 2026`. */
export function bucketTitle(t: number, bucket: UsageBucket, language: string, timeZone?: string): string {
  const bundle = dateBundle(language, timeZone);
  if (bucket === "hour") {
    return (bundle.titleHour ??= intl.DateTimeFormat(
      language,
      timeZone === undefined ? TITLE_HOUR_OPTS : { ...TITLE_HOUR_OPTS, timeZone },
    )).format(t);
  }
  if (bucket === "month") {
    return (bundle.titleMonth ??= intl.DateTimeFormat(
      language,
      timeZone === undefined ? TITLE_MONTH_OPTS : { ...TITLE_MONTH_OPTS, timeZone },
    )).format(t);
  }
  return (bundle.titleDay ??= intl.DateTimeFormat(
    language,
    timeZone === undefined ? TITLE_DAY_OPTS : { ...TITLE_DAY_OPTS, timeZone },
  )).format(t);
}

/** A moment of a top unit: `Oct 19, 14:05` in the person's language. */
export function formatWhen(ts: number, language: string, timeZone?: string): string {
  const bundle = dateBundle(language, timeZone);
  return (bundle.when ??= intl.DateTimeFormat(
    language,
    timeZone === undefined ? WHEN_OPTS : { ...WHEN_OPTS, timeZone },
  )).format(ts);
}

/** The smallest 1, 2 or 5 × 10^n at or above `value`, so axis ticks land on round numbers. */
export function niceMax(value: number): number {
  if (!(value > 0)) return 1;
  const power = 10 ** Math.floor(Math.log10(value));
  if (power >= value) return power;
  if (2 * power >= value) return 2 * power;
  if (5 * power >= value) return 5 * power;
  return 10 * power;
}

/** The plot area inside an SVG of `width` × `height`, after its axis margins. */
export interface Plot {
  width: number;
  height: number;
  left: number;
  right: number;
  top: number;
  bottom: number;
}

export const innerWidth = (plot: Plot) => plot.width - plot.left - plot.right;
export const innerHeight = (plot: Plot) => plot.height - plot.top - plot.bottom;

export interface BarSegment {
  kind: TokenKind;
  value: number;
  y: number;
  height: number;
}

export interface StackedBar {
  index: number;
  /** The bucket's slot: the hover target spans it. */
  slotX: number;
  slotWidth: number;
  /** The drawn bar inside the slot. */
  x: number;
  width: number;
  /** Bottom first; empty kinds left out. */
  segments: BarSegment[];
  total: number;
}

/** The surface gap between stacked segments, per the dataviz mark spec. */
const SEGMENT_GAP = 2;

/**
 * One bar per bucket with its token kinds stacked from the baseline, scaled so `max` reaches the
 * top. A segment keeps at least 1px so a small kind still shows; gaps come out of the segment
 * above, never off the bar's total height.
 */
export function stackedBars(series: UsagePoint[], plot: Plot, max: number): StackedBar[] {
  const len = series.length;
  const slot = innerWidth(plot) / Math.max(1, len);
  const width = Math.max(1, Math.min(28, slot * 0.72));
  const xOffset = (slot - width) / 2;
  const scale = innerHeight(plot) / Math.max(1, max);
  const baseline = plot.height - plot.bottom;
  const left = plot.left;
  const out: StackedBar[] = [];
  for (let index = 0; index < len; index += 1) {
    const point = series[index]!;
    let y = baseline;
    const segments: BarSegment[] = [];
    const input = point.input;
    if (input > 0) {
      const full = Math.max(1, input * scale);
      y -= full;
      segments.push({ kind: "input", value: input, y, height: full });
    }
    const cacheRead = point.cache_read;
    if (cacheRead > 0) {
      const full = Math.max(1, cacheRead * scale);
      const gap = segments.length ? Math.min(SEGMENT_GAP, full / 2) : 0;
      const height = Math.max(1, full - gap);
      y -= full;
      segments.push({ kind: "cache_read", value: cacheRead, y, height });
    }
    const cacheWrite = point.cache_write;
    if (cacheWrite > 0) {
      const full = Math.max(1, cacheWrite * scale);
      const gap = segments.length ? Math.min(SEGMENT_GAP, full / 2) : 0;
      const height = Math.max(1, full - gap);
      y -= full;
      segments.push({ kind: "cache_write", value: cacheWrite, y, height });
    }
    const output = point.output;
    if (output > 0) {
      const full = Math.max(1, output * scale);
      const gap = segments.length ? Math.min(SEGMENT_GAP, full / 2) : 0;
      const height = Math.max(1, full - gap);
      y -= full;
      segments.push({ kind: "output", value: output, y, height });
    }
    const slotX = left + index * slot;
    out.push({
      index,
      slotX,
      slotWidth: slot,
      x: slotX + xOffset,
      width,
      segments,
      total: input + output + cacheRead + cacheWrite,
    });
  }
  return out;
}

/** The x of bucket `index`'s center. */
export function slotCenter(index: number, count: number, plot: Plot): number {
  return plot.left + (index + 0.5) * (innerWidth(plot) / Math.max(1, count));
}

/** The y of `value` on a 0..`max` scale. */
export function scaleY(value: number, max: number, plot: Plot): number {
  return plot.height - plot.bottom - (value / Math.max(Number.EPSILON, max)) * innerHeight(plot);
}

/**
 * An SVG path through each bucket center; a null value breaks the line (no turn, no prompt
 * tokens), so a gap never draws as a drop to zero. A lone point between gaps is a dot-sized move.
 */
function fixed1(value: number): string {
  if (value >= 0 && value < 1e8) {
    const scaled = value * 10;
    const rounded = Math.round(scaled);
    const diff = scaled - rounded;
    if (diff > -0.499999 && diff < 0.499999) {
      const whole = (rounded / 10) | 0;
      const frac = rounded - whole * 10;
      return `${whole}.${frac}`;
    }
  }
  return value.toFixed(1);
}

export function linePath(values: (number | null)[], max: number, plot: Plot): string {
  const len = values.length;
  if (len === 0) return "";
  const left = plot.left;
  const stepX = innerWidth(plot) / Math.max(1, len);
  const baseline = plot.height - plot.bottom;
  const denom = Math.max(Number.EPSILON, max);
  const ih = innerHeight(plot);
  let path = "";
  let drawing = false;
  for (let index = 0; index < len; index += 1) {
    const value = values[index]!;
    if (value === null || !Number.isFinite(value)) {
      drawing = false;
      continue;
    }
    const x = fixed1(left + (index + 0.5) * stepX);
    const y = fixed1(baseline - (value / denom) * ih);
    path += `${drawing ? "L" : "M"}${x},${y}`;
    drawing = true;
  }
  return path;
}

/** The filled area between `low` and `high` per bucket, broken where either is null. */
export function bandPath(low: (number | null)[], high: (number | null)[], max: number, plot: Plot): string {
  const count = low.length;
  if (count === 0) return "";
  const left = plot.left;
  const stepX = innerWidth(plot) / Math.max(1, count);
  const baseline = plot.height - plot.bottom;
  const denom = Math.max(Number.EPSILON, max);
  const ih = innerHeight(plot);
  const xs: string[] = [];
  let path = "";
  let i = 0;
  while (i < count) {
    const lv = low[i];
    const hv = high[i];
    if (lv === null || lv === undefined || hv === null || hv === undefined) {
      i += 1;
      continue;
    }
    const runStart = i;
    i += 1;
    while (i < count) {
      const l = low[i];
      const h = high[i];
      if (l === null || l === undefined || h === null || h === undefined) break;
      i += 1;
    }
    const runEnd = i;
    const x0 = fixed1(left + (runStart + 0.5) * stepX);
    xs[runStart] = x0;
    path += `M${x0},${fixed1(baseline - (high[runStart]! / denom) * ih)}`;
    for (let k = runStart + 1; k < runEnd; k += 1) {
      const xk = fixed1(left + (k + 0.5) * stepX);
      xs[k] = xk;
      path += `L${xk},${fixed1(baseline - (high[k]! / denom) * ih)}`;
    }
    for (let k = runEnd - 1; k >= runStart; k -= 1) {
      path += `L${xs[k]!},${fixed1(baseline - (low[k]! / denom) * ih)}`;
    }
    path += "Z";
  }
  return path;
}

/**
 * Which bucket labels the x axis shows: about `room` of them, evenly spaced, last one always.
 */
export function axisLabelIndexes(count: number, room: number): number[] {
  if (count <= 0) return [];
  const step = Math.max(1, Math.ceil(count / Math.max(1, room)));
  const steps = Math.floor((count - 1) / step);
  const indexes: number[] = [];
  let value = count - 1 - steps * step;
  for (let i = 0; i <= steps; i += 1, value += step) indexes.push(value);
  return indexes;
}
