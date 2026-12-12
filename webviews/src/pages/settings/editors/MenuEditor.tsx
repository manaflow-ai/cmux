import { useStore } from "../context";
import { menuChoices, pickMenuChoice } from "./menuChoices";
import { Select } from "./Select";
import type { EditorProps } from "./types";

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
