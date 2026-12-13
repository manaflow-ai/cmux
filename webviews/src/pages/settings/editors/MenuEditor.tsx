import { useStore } from "../context";
import type { SchemaRow } from "../schema";
import type { SettingsStore } from "../store";
import { text } from "../strings";
import { Select } from "./Select";
import type { EditorProps } from "./types";

/** A menu row's shown value and its choices, as MenuEditor and its face (EditorFace) draw them. */
export function menuChoices(
  row: SchemaRow,
  value: unknown,
): { selected: string; options: { value: string; label: string }[] } {
  const unset = value === null || value === undefined;
  const hideUnset = row.key === "appearance.backgroundBlur";
  return {
    selected: unset ? (hideUnset ? "none" : "") : String(value),
    options: [
      ...(row.default === null && !hideUnset ? [{ value: "", label: text(row.default_label) }] : []),
      ...(row.choices ?? []).map((choice) => ({ value: choice.value, label: text(choice.title) })),
    ],
  };
}

/** A menu row's pick: the unset choice resets the row. */
export function pickMenuChoice(store: SettingsStore, row: SchemaRow, next: string): void {
  void (next === "" ? store.reset(row.key) : store.set(row.key, next));
}

/** A choice with more than three values, or one whose default is "unset" (shown as its label). */
export function MenuEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const { selected, options } = menuChoices(row, value);
  return (
    <Select
      value={selected}
      disabled={disabled}
      labelId={labelId}
      onChange={(next) => pickMenuChoice(store, row, next)}
    >
      {options.map((option) => (
        <option key={option.value} value={option.value}>
          {option.label}
        </option>
      ))}
    </Select>
  );
}
