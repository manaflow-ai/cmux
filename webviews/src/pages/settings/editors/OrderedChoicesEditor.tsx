import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import { Icon } from "../icons";
import { t, text } from "../strings";
import type { EditorProps } from "./types";

/**
 * An order of fixed choices (`sidebar.workspaceRow.secondLineOrder`): every choice once, with
 * move up and move down. Choices the stored list leaves out follow in the schema's order, as the
 * app reads them, so the list always shows the order that applies.
 */
export function OrderedChoicesEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const choiceValues: string[] = [];
  const titles = new Map<string, string>();
  const rawChoices = row.choices;
  if (rawChoices) {
    for (let i = 0; i < rawChoices.length; i += 1) {
      const choice = rawChoices[i]!;
      choiceValues.push(choice.value);
      titles.set(choice.value, text(choice.title));
    }
  }
  const order = orderedChoiceValues(choiceValues, value);
  const move = (index: number, by: number) => {
    const next = order.slice();
    const [item] = next.splice(index, 1);
    next.splice(index + by, 0, item!);
    void store.set(row.key, next);
  };
  return (
    <span className="folder-list" data-ordered-choices="" aria-labelledby={labelId}>
      {order.map((choice, index) => {
        const label = titles.get(choice) ?? choice;
        return (
          <span key={choice} className="folder-item" data-choice={choice}>
            <span className="folder-path">{label}</span>
            <Button
              type="button"
              icon
              size="sm"
              variant="ghost"
              className="icon-button"
              aria-label={`${t("settingsPage.moveUp")} ${label}`}
              disabled={disabled || index === 0}
              onClick={() => move(index, -1)}
            >
              <Icon name="chevron" className="icon-up" />
            </Button>
            <Button
              type="button"
              icon
              size="sm"
              variant="ghost"
              className="icon-button"
              aria-label={`${t("settingsPage.moveDown")} ${label}`}
              disabled={disabled || index === order.length - 1}
              onClick={() => move(index, 1)}
            >
              <Icon name="chevron" />
            </Button>
          </span>
        );
      })}
    </span>
  );
}

/** The stored values that are choices (first occurrence), then the choices it left out. */
export function orderedChoiceValues(choices: string[], value: unknown): string[] {
  if (choices.length === 0) return [];
  if (!Array.isArray(value) || value.length === 0) return choices.slice();
  const allowed = new Set<string>();
  for (let i = 0; i < choices.length; i += 1) allowed.add(choices[i]!);
  const seen = new Set<string>();
  const out: string[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (typeof item === "string" && allowed.has(item) && !seen.has(item)) {
      seen.add(item);
      out.push(item);
    }
  }
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    if (!seen.has(choice)) out.push(choice);
  }
  return out;
}
