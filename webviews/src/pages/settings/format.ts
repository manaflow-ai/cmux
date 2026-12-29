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

function shownUnitKind(range: NumberRange | undefined): ShownUnit | undefined {
  const unit = range?.unit;
  if (!range || (unit !== "seconds" && unit !== "minutes")) return unit;
  const seconds = unit === "seconds" ? 1 : MINUTE;
  const minSec = range.min * seconds;
  const stepSec = range.step * seconds;
  if (minSec % QUARTER_HOUR === 0 && stepSec % QUARTER_HOUR === 0 && range.max * seconds >= DAY) return "hours";
  if (unit === "seconds" && minSec % MINUTE === 0 && stepSec % MINUTE === 0) return "minutes";
  return unit;
}

function shownUnitFactor(range: NumberRange | undefined): number {
  const unit = range?.unit;
  if (!range || (unit !== "seconds" && unit !== "minutes")) return 1;
  const seconds = unit === "seconds" ? 1 : MINUTE;
  const minSec = range.min * seconds;
  const stepSec = range.step * seconds;
  if (minSec % QUARTER_HOUR === 0 && stepSec % QUARTER_HOUR === 0 && range.max * seconds >= DAY) {
    return HOUR / seconds;
  }
  if (unit === "seconds" && minSec % MINUTE === 0 && stepSec % MINUTE === 0) return MINUTE;
  return 1;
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
  const minSec = range.min * seconds;
  const stepSec = range.step * seconds;
  if (minSec % QUARTER_HOUR === 0 && stepSec % QUARTER_HOUR === 0 && range.max * seconds >= DAY) {
    return { unit: "hours", factor: HOUR / seconds };
  }
  if (unit === "seconds" && minSec % MINUTE === 0 && stepSec % MINUTE === 0) {
    return { unit: "minutes", factor: MINUTE };
  }
  return { unit, factor: 1 };
}

/** The number shown in a field: fractions as percent, durations in their shown unit, rounded to the
 * step's precision. */
export function displayNumber(value: number, range: NumberRange | undefined): string {
  const shown = isFraction(range) ? value * 100 : value / shownUnitFactor(range);
  return String(Math.round(shown * 1000) / 1000);
}

/** Parses a field's text (in the shown unit) back into a stored number, or null. */
export function parseNumber(input: string, range: NumberRange | undefined): number | null {
  const trimmed = input.trim();
  if (trimmed.length === 0) return null;
  const normalized = trimmed.indexOf(",") === -1 ? trimmed : trimmed.replace(",", ".");
  const number = Number(normalized);
  if (!Number.isFinite(number)) return null;
  return isFraction(range) ? number / 100 : number * shownUnitFactor(range);
}

export function clamp(value: number, range: NumberRange | undefined): number {
  if (!range) return value;
  return Math.min(range.max, Math.max(range.min, value));
}

let cachedUnitLocale: string | undefined;
let cachedMsLabel: string | undefined;
let cachedHoursLabel: string | undefined;
let cachedDaysLabel: string | undefined;
let cachedFractionLabel: string | undefined;

function ensureUnitLocale(loc: string): void {
  if (cachedUnitLocale !== loc) {
    cachedUnitLocale = loc;
    cachedMsLabel = undefined;
    cachedHoursLabel = undefined;
    cachedDaysLabel = undefined;
    cachedFractionLabel = undefined;
  }
}

function findPartValue(parts: readonly Intl.NumberFormatPart[], type: Intl.NumberFormatPartTypes): string | undefined {
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (part.type === type) return part.value;
  }
  return undefined;
}

/** The unit beside a number field ("pt", "ms", "s", "min", "hr", "days", "%", or nothing for counts). */
export function unitLabel(range: NumberRange | undefined): string {
  switch (shownUnitKind(range)) {
    case "points":
      return unitSuffix("settingsPage.points");
    case "milliseconds": {
      // The short millisecond unit of the page's locale ("ms"), from Intl.
      const loc = locale();
      ensureUnitLocale(loc);
      if (cachedMsLabel === undefined) {
        cachedMsLabel =
          findPartValue(
            intl.NumberFormat(loc, { style: "unit", unit: "millisecond", unitDisplay: "short" }).formatToParts(2),
            "unit",
          ) ?? "ms";
      }
      return cachedMsLabel;
    }
    case "seconds":
      return unitSuffix("settingsPage.seconds");
    case "minutes":
      return unitSuffix("settingsPage.minutes");
    case "hours": {
      // The short hour unit of the page's locale ("hr"), from Intl.
      const loc = locale();
      ensureUnitLocale(loc);
      if (cachedHoursLabel === undefined) {
        cachedHoursLabel =
          findPartValue(
            intl.NumberFormat(loc, { style: "unit", unit: "hour", unitDisplay: "short" }).formatToParts(2),
            "unit",
          ) ?? "h";
      }
      return cachedHoursLabel;
    }
    case "days": {
      // The plural day unit of the page's locale ("days", "日"), from Intl.
      const loc = locale();
      ensureUnitLocale(loc);
      if (cachedDaysLabel === undefined) {
        cachedDaysLabel =
          findPartValue(
            intl.NumberFormat(loc, { style: "unit", unit: "day", unitDisplay: "long" }).formatToParts(2),
            "unit",
          ) ?? "";
      }
      return cachedDaysLabel;
    }
    case "fraction": {
      const loc = locale();
      ensureUnitLocale(loc);
      if (cachedFractionLabel === undefined) {
        cachedFractionLabel =
          findPartValue(intl.NumberFormat(loc, { style: "percent" }).formatToParts(1), "percentSign") ?? "%";
      }
      return cachedFractionLabel;
    }
    default:
      return "";
  }
}

/** Searchable text of a row's current value. */
export function valueText(row: SchemaRow, value: unknown): string {
  if (value === null || value === undefined) return text(row.default_label);
  const choices = row.choices;
  if (choices) {
    for (let i = 0; i < choices.length; i += 1) {
      const item = choices[i]!;
      if (item.value === value) return `${text(item.title)} ${item.value}`;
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
    let first = true;
    for (const key in record) {
      if (!Object.hasOwn(record, key)) continue;
      const entry = record[key];
      const rendered = entry === null || entry === undefined ? "" : String(entry);
      if (first) {
        out = `${key} ${rendered}`;
        first = false;
      } else {
        out += ` ${key} ${rendered}`;
      }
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
