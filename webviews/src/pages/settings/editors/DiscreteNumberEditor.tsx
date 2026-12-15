import { useState } from "react";
import { useStore } from "../context";
import { displayNumber, unitLabel } from "../format";
import type { SchemaRow } from "../schema";
import { t, text } from "../strings";
import { NumberField } from "./NumberField";
import { Select } from "./Select";
import { TabSizeEditor } from "./TabSizeEditor";
import type { EditorProps } from "./types";

const CUSTOM = "__custom__";

type DiscreteConfig = {
  presets: readonly number[];
  format(value: number, row: SchemaRow): string;
};

const FONT_SIZE_PRESETS = [9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32] as const;
const TAB_SIZE_PRESETS = [2, 4, 8] as const;

const DISCRETE_CONFIGS: Readonly<Record<string, DiscreteConfig>> = {
  "terminal.fontSize": {
    presets: FONT_SIZE_PRESETS,
    format: (value, row) => formatWithUnit(value, row),
  },
  "editor.fontSize": {
    presets: FONT_SIZE_PRESETS,
    format: (value, row) => formatWithUnit(value, row),
  },
  "editor.tabSize": {
    presets: TAB_SIZE_PRESETS,
    format: (value) => (value === 1 ? "1 space" : `${value} spaces`),
  },
};

function formatWithUnit(value: number, row: SchemaRow): string {
  const num = displayNumber(value, row.range);
  const unit = unitLabel(row.range);
  return unit ? `${num} ${unit}` : num;
}

/**
 * Clean discrete preset dropdown for numeric settings with common presets (`terminal.fontSize`,
 * `editor.fontSize`, `editor.tabSize`), matching `DurationEditor` and `ZoomEditor`. Always keeps
 * any custom stored value as a selectable option and offers `Custom…` for arbitrary in-range entry.
 */
export function DiscreteNumberEditor(props: EditorProps) {
  if (props.row.key === "editor.tabSize") return <TabSizeEditor {...props} />;
  const { row, value, disabled, labelId } = props;
  const store = useStore();
  const range = row.range!;
  const config = DISCRETE_CONFIGS[row.key]!;
  const [customPicked, setCustomPicked] = useState(false);
  const [seenValue, setSeenValue] = useState(value);
  if (!Object.is(seenValue, value)) {
    setSeenValue(value);
    if (customPicked) setCustomPicked(false);
  }

  const stored = typeof value === "number" ? value : null;
  const hasUnsetDefault = row.default === null && row.default_label !== null;
  const current = stored ?? (typeof row.default === "number" ? row.default : null);
  const basePresets = config.presets.filter((n) => n >= range.min && n <= range.max);
  const fixed = [stored, typeof row.default === "number" ? row.default : null].filter((n): n is number => n !== null);
  const options = [...new Set([...basePresets, ...fixed])].sort((a, b) => a - b);
  const selectValue = customPicked ? CUSTOM : current === null ? "" : String(current);

  return (
    <span className="choice-or-number">
      {customPicked && (
        <span
          className="choice-or-number-custom"
          onBlur={(event) => {
            if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setCustomPicked(false);
          }}
        >
          <NumberField
            value={stored}
            range={range}
            placeholder={String(current ?? range.placeholder)}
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
        value={selectValue}
        disabled={disabled}
        labelId={labelId}
        onChange={(next) => {
          setCustomPicked(next === CUSTOM);
          if (next === "" && hasUnsetDefault) void store.reset(row.key);
          else if (next !== CUSTOM) void store.set(row.key, Number(next));
        }}
      >
        {hasUnsetDefault && <option value="">{text(row.default_label)}</option>}
        {options.map((n) => (
          <option key={n} value={String(n)}>
            {config.format(n, row)}
          </option>
        ))}
        <option value={CUSTOM}>{t("settingsPage.custom")}</option>
      </Select>
    </span>
  );
}
