import { useState } from "react";
import { useStore } from "../context";
import type { SchemaRow } from "../schema";
import { t, text } from "../strings";
import { durationLabel } from "./DurationEditor";
import { NumberField } from "./NumberField";
import { Select } from "./Select";
import type { EditorProps } from "./types";

const custom = "__custom__";
const NUM_PREFIX = "__num__:";

const UNIT_SECONDS: Partial<Record<string, number>> = { seconds: 1, minutes: 60 };
const TIME_PRESETS_SECONDS = [15, 30, 60, 5 * 60, 15 * 60, 30 * 60] as const;

function durationPresetsFor(row: SchemaRow): number[] {
  const range = row.range;
  const factor = range ? UNIT_SECONDS[range.unit] : undefined;
  if (!range || factor === undefined || typeof row.default !== "number") return [];
  const inBounds = TIME_PRESETS_SECONDS.map((s) => s / factor).filter(
    (v) => Number.isInteger(v) && v >= range.min && v <= range.max,
  );
  return [...new Set([...inBounds, row.default])].sort((a, b) => a - b);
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
  const presets = durationPresetsFor(row);
  const factor = row.range ? (UNIT_SECONDS[row.range.unit] ?? 1) : 1;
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
