import { useStore } from "../context";
import { text } from "../strings";
import { Switch } from "./ToggleEditor";
import type { EditorProps } from "./types";

/**
 * Any subset of fixed choices (`browser.toolbarButtons`): one switch per choice, in the schema's
 * order. A missing key shows the default; a switch writes the whole list back in choice order.
 */
export function ChoiceSetEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const choices = row.choices ?? [];
  const choiceValues: string[] = [];
  for (let i = 0; i < choices.length; i += 1) choiceValues.push(choices[i]!.value);
  const selected = choiceSetValues(choiceValues, value === undefined || value === null ? row.default : value);
  const selectedSet = new Set(selected);
  const toggle = (choice: string, on: boolean) => {
    const next: string[] = [];
    for (let i = 0; i < choices.length; i += 1) {
      const item = choices[i]!.value;
      if (item === choice ? on : selectedSet.has(item)) next.push(item);
    }
    void store.set(row.key, next);
  };
  return (
    <span className="folder-list" data-choice-set="" aria-labelledby={labelId}>
      {choices.map((choice) => {
        const id = `${labelId}-${choice.value}`;
        return (
          <span key={choice.value} className="folder-item" data-choice={choice.value}>
            <span className="folder-path" id={id}>
              {text(choice.title)}
            </span>
            <Switch
              checked={selectedSet.has(choice.value)}
              disabled={disabled}
              labelId={id}
              onToggle={(next) => toggle(choice.value, next)}
            />
          </span>
        );
      })}
    </span>
  );
}

/** The stored values that are choices, in the choices' order. */
export function choiceSetValues(choices: string[], value: unknown): string[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const stored = new Set<string>();
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (typeof item === "string") stored.add(item);
  }
  if (stored.size === 0) return [];
  const out: string[] = [];
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    if (stored.has(choice)) out.push(choice);
  }
  return out;
}
