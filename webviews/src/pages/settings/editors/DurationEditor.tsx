import { useState } from "react";
import { useStore } from "../context";
import type { SchemaRow } from "../schema";
import { locale, t } from "../strings";
import { NumberField } from "./NumberField";
import { Select } from "./Select";
import type { EditorProps } from "./types";
import { intl } from "../../../ui/intl";

/** Seconds in one of a row's time units. Milliseconds rows (delays, animation times) keep their slider. */
const UNIT_SECONDS: Partial<Record<string, number>> = { seconds: 1, minutes: 60, hours: 3600, days: 86400 };

/** The durations a person thinks in, in seconds: the menu offers those the row's range and step allow. */
const PRESETS = [
  5,
  10,
  15,
  30,
  60,
  2 * 60,
  5 * 60,
  10 * 60,
  15 * 60,
  30 * 60,
  3600,
  2 * 3600,
  3 * 3600,
  6 * 3600,
  12 * 3600,
  86400,
  2 * 86400,
  3 * 86400,
  7 * 86400,
  14 * 86400,
  30 * 86400,
  90 * 86400,
  180 * 86400,
  365 * 86400,
];

/** The fewest preset durations that make a menu worth more than the slider. */
const MIN_PRESETS = 4;

const custom = "__custom__";

/** A row's unit as the name a duration label formats a zero in. */
const UNIT_NAMES: Partial<Record<string, Intl.NumberFormatOptions["unit"]>> = {
  seconds: "second",
  minutes: "minute",
  hours: "hour",
  days: "day",
};

const DURATION_UNITS: ReadonlyArray<readonly [Intl.NumberFormatOptions["unit"], number]> = [
  ["week", 7 * 86400],
  ["day", 86400],
  ["hour", 3600],
  ["minute", 60],
];

const UNIT_FORMAT_OPTIONS: Record<string, Intl.NumberFormatOptions> = {
  week: { style: "unit", unit: "week", unitDisplay: "long" },
  day: { style: "unit", unit: "day", unitDisplay: "long" },
  hour: { style: "unit", unit: "hour", unitDisplay: "long" },
  minute: { style: "unit", unit: "minute", unitDisplay: "long" },
  second: { style: "unit", unit: "second", unitDisplay: "long" },
};

function formatDurationUnit(unit: Intl.NumberFormatOptions["unit"], value: number): string {
  const opts = (unit && UNIT_FORMAT_OPTIONS[unit]) || { style: "unit", unit, unitDisplay: "long" };
  return intl.NumberFormat(locale(), opts).format(value);
}

function insertSortedUniqueNumber(values: number[], value: number): void {
  let lo = 0;
  let hi = values.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    const cur = values[mid]!;
    if (cur === value) return;
    if (cur < value) lo = mid + 1;
    else hi = mid;
  }
  values.push(value);
  for (let i = values.length - 1; i > lo; i -= 1) values[i] = values[i - 1]!;
  values[lo] = value;
}

/** The presets a row's range and step allow, in the row's unit. */
function presetsOf(row: SchemaRow): number[] {
  const range = row.range!;
  const factor = UNIT_SECONDS[range.unit]!;
  const out: number[] = [];
  for (let i = 0; i < PRESETS.length; i += 1) {
    const value = PRESETS[i]! / factor;
    if (value < range.min || value > range.max) continue;
    const steps = (value - range.min) / range.step;
    if (Math.abs(steps - Math.round(steps)) < 1e-9) out.push(value);
  }
  return out;
}

/**
 * A time row whose range is too wide for a slider (Hibernate After: 5 minutes to a week, so an hour
 * sits at the track's very start; Lucas 2026-11-11). Such a row is a menu of durations instead, as
 * macOS's own settings are ("Turn display off after"), when its range spans an hour or more and the
 * menu has several durations to offer. A row whose default is 0 keeps its slider: its 0 means
 * something of its own ("no limit", "at once") that a duration menu cannot name.
 */
export function isDuration(row: SchemaRow): boolean {
  const range = row.range;
  const factor = range ? UNIT_SECONDS[range.unit] : undefined;
  if (!range || factor === undefined || range.step <= 0) return false;
  if (range.min === 0 && row.default === 0) return false;
  if ((range.max - range.min) * factor < 3600) return false;
  let count = 0;
  for (let i = 0; i < PRESETS.length; i += 1) {
    const value = PRESETS[i]! / factor;
    if (value < range.min || value > range.max) continue;
    const steps = (value - range.min) / range.step;
    if (Math.abs(steps - Math.round(steps)) < 1e-9) {
      count += 1;
      if (count >= MIN_PRESETS) return true;
    }
  }
  return false;
}

/** "1 hour", "15 minutes", "2 weeks": the largest unit that holds the duration whole, in the page's
 * language; a zero reads in `zeroUnit` (the row's own unit), never as seconds of a days row. */
export function durationLabel(seconds: number, zeroUnit: Intl.NumberFormatOptions["unit"] = "second"): string {
  if (seconds === 0) return formatDurationUnit(zeroUnit, 0);
  if (seconds > 0) {
    for (let i = 0; i < DURATION_UNITS.length; i += 1) {
      const [unit, size] = DURATION_UNITS[i]!;
      if (seconds % size === 0) return formatDurationUnit(unit, seconds / size);
    }
  }
  return formatDurationUnit("second", seconds);
}

/** The menu's values in the row's unit: the presets on its step, plus the stored value and default. */
function durations(row: SchemaRow, current: number): number[] {
  const out = presetsOf(row);
  insertSortedUniqueNumber(out, current);
  if (typeof row.default === "number") insertSortedUniqueNumber(out, row.default);
  return out;
}

export function DurationEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const range = row.range!;
  const factor = UNIT_SECONDS[range.unit]!;
  const [customPicked, setCustomPicked] = useState(false);
  // A new value from outside the menu (another client, the context menu's reset) ends a Custom… pick
  // that wrote nothing, so the row shows its value in the menu again.
  const [seenValue, setSeenValue] = useState(value);
  if (!Object.is(seenValue, value)) {
    setSeenValue(value);
    if (customPicked) setCustomPicked(false);
  }
  const stored = typeof value === "number" ? value : null;
  const current = stored ?? (typeof row.default === "number" ? row.default : range.placeholder);
  return (
    <span className="choice-or-number">
      {/* The field opens left of the menu, so the menu the person just used stays in place. */}
      {customPicked && (
        // Leaving the field without a new value (the same number, or nothing typed) writes nothing, so
        // the field closes here and the menu shows the row's value again instead of "Custom…".
        <span
          className="choice-or-number-custom"
          onBlur={(event) => {
            if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setCustomPicked(false);
          }}
        >
          <NumberField
            value={stored}
            range={range}
            placeholder={String(current)}
            disabled={disabled}
            labelId={labelId}
            onCommit={(next) => {
              setCustomPicked(false);
              void store.set(row.key, next);
            }}
          />
        </span>
      )}
      <Select
        value={customPicked ? custom : String(current)}
        disabled={disabled}
        labelId={labelId}
        onChange={(next) => {
          setCustomPicked(next === custom);
          if (next !== custom) void store.set(row.key, Number(next));
        }}
      >
        {durations(row, current).map((duration) => (
          <option key={duration} value={String(duration)}>
            {durationLabel(duration * factor, UNIT_NAMES[range.unit])}
          </option>
        ))}
        <option value={custom}>{t("settingsPage.custom")}</option>
      </Select>
    </span>
  );
}
