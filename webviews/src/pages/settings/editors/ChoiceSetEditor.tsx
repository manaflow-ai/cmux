import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import { text } from "../strings";
import type { EditorProps } from "./types";

/**
 * Any subset of fixed choices (`browser.toolbarButtons`): compact interactive toggle chips in the
 * schema's order. A missing key shows the default; toggling a chip writes the whole list back in
 * choice order.
 */
export function ChoiceSetEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const choices = row.choices ?? [];
  const selected = choiceSetValues(
    choices.map((choice) => choice.value),
    value === undefined || value === null ? row.default : value,
  );
  const toggle = (choice: string, on: boolean) => {
    const next = choices.map((item) => item.value).filter((item) => (item === choice ? on : selected.includes(item)));
    void store.set(row.key, next);
  };
  return (
    // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
    <div className="choice-chip-set" role="group" data-choice-set="" aria-labelledby={labelId}>
      {choices.map((choice) => {
        const on = selected.includes(choice.value);
        return (
          <Button
            key={choice.value}
            bare
            type="button"
            // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- toggle chip represents a boolean option in the set
            role="switch"
            aria-checked={on}
            className="choice-chip"
            data-choice={choice.value}
            data-on={on ? "" : undefined}
            disabled={disabled}
            onClick={() => toggle(choice.value, !on)}
          >
            <span className="choice-chip-dot" aria-hidden="true" />
            <span>{text(choice.title)}</span>
          </Button>
        );
      })}
    </div>
  );
}

/** The stored values that are choices, in the choices' order. */
export function choiceSetValues(choices: string[], value: unknown): string[] {
  const stored = Array.isArray(value) ? value.filter((item): item is string => typeof item === "string") : [];
  return choices.filter((choice) => stored.includes(choice));
}
