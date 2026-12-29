import { useMemo, useState } from "react";
import { useStore } from "../context";
import { t, text } from "../strings";
import { durationLabel } from "./DurationEditor";
import { NumberField } from "./NumberField";
import { Select } from "./Select";
import type { EditorProps } from "./types";

const custom = "__custom__";
const NUM_PREFIX = "__num__:";

const TIME_PRESETS_SECONDS = [15, 30, 60, 5 * 60, 15 * 60, 30 * 60] as const;
const EMPTY_PRESETS: readonly number[] = [];

function unitSeconds(unit: string | undefined): number | undefined {
  if (unit === "seconds") return 1;
  if (unit === "minutes") return 60;
  return undefined;
}

function durationPresetsFor(
  unit: string | undefined,
  min: number | undefined,
  max: number | undefined,
  defaultValue: unknown,
): readonly number[] {
  const factor = unitSeconds(unit);
  if (factor === undefined || min === undefined || max === undefined || typeof defaultValue !== "number") {
    return EMPTY_PRESETS;
  }
  const out: number[] = [];
  let insertedDefault = false;
  for (let i = 0; i < TIME_PRESETS_SECONDS.length; i += 1) {
    const v = TIME_PRESETS_SECONDS[i]! / factor;
    if (!Number.isInteger(v) || v < min || v > max) continue;
    if (!insertedDefault && defaultValue <= v) {
      if (defaultValue < v) out.push(defaultValue);
      insertedDefault = true;
    }
    out.push(v);
  }
  if (!insertedDefault) out.push(defaultValue);
  return out;
}

/**
 * A menu of named choices plus "Custom…", which shows a number field. A row whose default is
 * "unset" (`browser.hibernation`: never discard) lists that first, by its label; picking it
 * removes the key. A time-unit row whose default is a number (`browser.freezeHiddenTabs`: 30s)
 * offers common duration presets so its default renders as a single clean dropdown instead of
 * opening as "Custom…".
 */
export function ChoiceOrNumberEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const [customPicked, setCustomPicked] = useState(false);
  // A new value from outside the menu (Reset, another client) ends a Custom… pick that wrote
  // nothing, so a reset row shows its default instead of an empty number field.
  const [seenValue, setSeenValue] = useState(value);
  if (!Object.is(seenValue, value)) {
    setSeenValue(value);
    if (customPicked) setCustomPicked(false);
  }
  const rangeUnit = row.range?.unit;
  const rangeMin = row.range?.min;
  const rangeMax = row.range?.max;
  const presets = useMemo(
    () => durationPresetsFor(rangeUnit, rangeMin, rangeMax, row.default),
    [rangeUnit, rangeMin, rangeMax, row.default],
  );
  const factor = unitSeconds(rangeUnit) ?? 1;
  const isNumber = typeof value === "number";
  const isPresetNumber = isNumber && presets.includes(value);
  const showCustom = (isNumber && !isPresetNumber) || customPicked;
  const selectValue = showCustom ? custom : isPresetNumber ? `${NUM_PREFIX}${value}` : String(value ?? "");
  return (
    <span className="choice-or-number">
      {/* The field opens left of the menu, so the menu the person just used stays in place. */}
      {showCustom && (
        <NumberField
          value={isNumber ? value : null}
          range={row.range}
          placeholder={String(row.range?.placeholder ?? "")}
          disabled={disabled}
          labelId={labelId}
          onCommit={(next) => {
            setCustomPicked(false);
            void store.set(row.key, next);
          }}
        />
      )}
      <Select
        value={selectValue}
        disabled={disabled}
        labelId={labelId}
        onChange={(next) => {
          setCustomPicked(next === custom);
          if (next === "" && row.default === null) void store.reset(row.key);
          else if (next.startsWith(NUM_PREFIX)) void store.set(row.key, Number(next.slice(NUM_PREFIX.length)));
          else if (next !== custom) void store.set(row.key, next);
        }}
      >
        {row.default === null && <option value="">{text(row.default_label)}</option>}
        {presets.map((preset) => (
          <option key={`num-${preset}`} value={`${NUM_PREFIX}${preset}`}>
            {durationLabel(preset * factor)}
          </option>
        ))}
        {(row.choices ?? []).map((choice) => (
          <option key={choice.value} value={choice.value}>
            {text(choice.title)}
          </option>
        ))}
        <option value={custom}>{t("settingsPage.custom")}</option>
      </Select>
    </span>
  );
}
