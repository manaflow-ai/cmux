// Display text for values: choice titles, numbers with units, percent for fractions.
import type { CSSProperties } from "react";
import { locale, t, text, unitSuffix } from "./strings";
import type { HostLists } from "./ops";
import type { NumberRange, SchemaRow } from "./schema";
import { intl } from "../../ui/intl";

/** The settings file's name from the path the app loaded (cmux-next.json, or the file
 * CMUX_NEXT_CONFIG_FILE names); "Settings File" until the host lists arrive. */
export function settingsFileName(host: HostLists | null): string {
  const path = host?.settings_file;
  if (path) {
    const slash = path.lastIndexOf("/");
    const name = slash >= 0 ? path.slice(slash + 1) : path;
    if (name) return name;
  }
  return t("settingsWindow.settingsFile");
}

export function isFraction(range: NumberRange | undefined): boolean {
  return range?.unit === "fraction";
}

/** The unit a duration is shown in: never more digits than it needs (Leo 2026-10-30, Check Every
 * read "3600 s": "look for wastage"). The stored value and the schema's unit do not change; the page
 * converts only where it shows and reads the number (design/settings.md, "Human units"). */
type ShownUnit = NumberRange["unit"] | "hours";

const MINUTE = 60;
const QUARTER_HOUR = 15 * MINUTE;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const MS_UNIT_OPTS: Intl.NumberFormatOptions = { style: "unit", unit: "millisecond", unitDisplay: "short" };
const HOUR_UNIT_OPTS: Intl.NumberFormatOptions = { style: "unit", unit: "hour", unitDisplay: "short" };
const DAY_UNIT_OPTS: Intl.NumberFormatOptions = { style: "unit", unit: "day", unitDisplay: "long" };
const PERCENT_OPTS: Intl.NumberFormatOptions = { style: "percent" };

let unitCacheLocale = "";
let unitCacheMs: string | undefined;
let unitCacheHour: string | undefined;
let unitCacheDay: string | undefined;
let unitCachePercent: string | undefined;

function partValue(
  loc: string,
  options: Intl.NumberFormatOptions,
  sample: number,
  partType: string,
  fallback: string,
): string {
  const parts = intl.NumberFormat(loc, options).formatToParts(sample);
  for (let i = 0; i < parts.length; i += 1) {
    if (parts[i]!.type === partType) return parts[i]!.value;
  }
  return fallback;
}

function isWholeSpan(min: number, step: number, seconds: number, span: number): boolean {
  return (min * seconds) % span === 0 && (step * seconds) % span === 0;
}

/**
 * The unit a range is shown in, and how many stored units make one shown unit. A seconds range
 * whose bounds and step are whole quarter hours and that reaches a day reads in hours (Check Every:
 * 15 min to a week, "1 hr"); one in whole minutes reads in minutes ("10 min"); a finer one stays
 * in seconds. A minutes range of whole quarter hours that reaches a day reads in hours too.
 */
export function shownUnit(range: NumberRange | undefined): { unit: ShownUnit | undefined; factor: number } {
  const unit = range?.unit;
  if (!range || (unit !== "seconds" && unit !== "minutes")) return { unit, factor: 1 };
  const seconds = unit === "seconds" ? 1 : MINUTE;
  if (isWholeSpan(range.min, range.step, seconds, QUARTER_HOUR) && range.max * seconds >= DAY)
    return { unit: "hours", factor: HOUR / seconds };
  if (unit === "seconds" && isWholeSpan(range.min, range.step, seconds, MINUTE))
    return { unit: "minutes", factor: MINUTE };
  return { unit, factor: 1 };
}

/** The number shown in a field: fractions as percent, durations in their shown unit, rounded to the
 * step's precision. */
export function displayNumber(value: number, range: NumberRange | undefined): string {
  const shown = isFraction(range) ? value * 100 : value / shownUnit(range).factor;
  return String(Math.round(shown * 1000) / 1000);
}

/** Parses a field's text (in the shown unit) back into a stored number, or null. */
export function parseNumber(input: string, range: NumberRange | undefined): number | null {
  const trimmed = input.trim();
  if (trimmed === "") return null;
  const number = Number(trimmed.includes(",") ? trimmed.replace(",", ".") : trimmed);
  if (!Number.isFinite(number)) return null;
  return isFraction(range) ? number / 100 : number * shownUnit(range).factor;
}

export function clamp(value: number, range: NumberRange | undefined): number {
  if (!range) return value;
  return Math.min(range.max, Math.max(range.min, value));
}

/** The unit beside a number field ("pt", "ms", "s", "min", "hr", "days", "%", or nothing for counts). */
export function unitLabel(range: NumberRange | undefined): string {
  const unit = shownUnit(range).unit;
  if (unit === "points") return unitSuffix("settingsPage.points");
  if (unit === "seconds") return unitSuffix("settingsPage.seconds");
  if (unit === "minutes") return unitSuffix("settingsPage.minutes");
  if (unit !== "milliseconds" && unit !== "hours" && unit !== "days" && unit !== "fraction") return "";
  const loc = locale();
  if (loc !== unitCacheLocale) {
    unitCacheLocale = loc;
    unitCacheMs = undefined;
    unitCacheHour = undefined;
    unitCacheDay = undefined;
    unitCachePercent = undefined;
  }
  switch (unit) {
    case "milliseconds":
      // The short millisecond unit of the page's locale ("ms"), from Intl.
      if (unitCacheMs === undefined) unitCacheMs = partValue(loc, MS_UNIT_OPTS, 2, "unit", "ms");
      return unitCacheMs;
    case "hours":
      // The short hour unit of the page's locale ("hr"), from Intl.
      if (unitCacheHour === undefined) unitCacheHour = partValue(loc, HOUR_UNIT_OPTS, 2, "unit", "h");
      return unitCacheHour;
    case "days":
      // The plural day unit of the page's locale ("days", "日"), from Intl.
      if (unitCacheDay === undefined) unitCacheDay = partValue(loc, DAY_UNIT_OPTS, 2, "unit", "");
      return unitCacheDay;
    case "fraction":
      if (unitCachePercent === undefined) unitCachePercent = partValue(loc, PERCENT_OPTS, 1, "percentSign", "%");
      return unitCachePercent;
  }
}

/** Searchable text of a row's current value. */
export function valueText(row: SchemaRow, value: unknown): string {
  if (value === null || value === undefined) return text(row.default_label);
  const choices = row.choices;
  if (choices) {
    for (let i = 0; i < choices.length; i += 1) {
      const choice = choices[i]!;
      if (choice.value === value) return `${text(choice.title)} ${choice.value}`;
    }
  }
  if (row.kind === "sound") return soundTitle(String(value));
  if (typeof value === "number") return `${displayNumber(value, row.range)} ${unitLabel(row.range)}`;
  if (typeof value === "boolean") return "";
  if (Array.isArray(value)) return value.join(" ");
  // A map (browser.siteEngines) is found by its keys too: "spotify.com webkit".
  if (typeof value === "object") {
    const record = value as Record<string, unknown>;
    let out = "";
    for (const key in record) {
      if (!Object.hasOwn(record, key)) continue;
      const entry = record[key];
      const formatted = entry === null || entry === undefined ? "" : String(entry);
      out = out ? `${out} ${key} ${formatted}` : `${key} ${formatted}`;
    }
    return out;
  }
  return String(value);
}

export function soundTitle(name: string): string {
  if (name === "default") return t("settingsPage.soundDefault");
  if (name === "none") return t("settingsPage.soundNone");
  return name;
}

/** A settings slider's `--range-p`: where `value` sits between `min` and `max` (0 to 1), so its
 * track fills up to the knob (refined.css). */
export function rangeFill(value: number, min: number, max: number): CSSProperties {
  const p = max > min ? Math.min(Math.max((value - min) / (max - min), 0), 1) : 0;
  return { "--range-p": String(p) } as CSSProperties;
}
