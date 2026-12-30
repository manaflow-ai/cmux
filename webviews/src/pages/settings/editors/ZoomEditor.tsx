import { useStore } from "../context";
import { locale } from "../strings";
import { Select } from "./Select";
import type { EditorProps } from "./types";
import { intl } from "../../../ui/intl";

const PRESETS = [0.25, 0.33, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5];

export function ZoomEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const range = row.range!;
  const current = typeof value === "number" ? value : typeof row.default === "number" ? row.default : range.placeholder;
  const levels: number[] = [];
  let inserted = false;
  for (let i = 0; i < PRESETS.length; i += 1) {
    const level = PRESETS[i]!;
    if (level < range.min || level > range.max) continue;
    if (!inserted && current <= level) {
      if (current < level) levels.push(current);
      inserted = true;
    }
    levels.push(level);
  }
  if (!inserted) levels.push(current);
  const format = intl.NumberFormat(locale(), { style: "percent", maximumFractionDigits: 3 });
  return (
    <Select
      value={String(current)}
      disabled={disabled}
      labelId={labelId}
      onChange={(next) => void store.set(row.key, Number(next))}
    >
      {levels.map((level) => (
        <option key={level} value={String(level)}>
          {format.format(level)}
        </option>
      ))}
    </Select>
  );
}
