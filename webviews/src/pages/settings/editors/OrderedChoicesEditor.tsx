import { useMemo } from "react";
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
  const { choiceValues, titles } = useMemo(() => {
    const choices = row.choices;
    const values: string[] = [];
    const map = new Map<string, string>();
    if (choices) {
      for (let i = 0; i < choices.length; i += 1) {
        const choice = choices[i]!;
        values.push(choice.value);
        map.set(choice.value, text(choice.title));
      }
    }
    return { choiceValues: values, titles: map };
  }, [row.choices]);
  const order = useMemo(() => orderedChoiceValues(choiceValues, value), [choiceValues, value]);
  const move = (index: number, by: number) => {
    const next = [...order];
    const [item] = next.splice(index, 1);
    next.splice(index + by, 0, item!);
    void store.set(row.key, next);
  };
  return (
    <span className="folder-list" data-ordered-choices="" aria-labelledby={labelId}>
      {order.map((choice, index) => (
        <span key={choice} className="folder-item" data-choice={choice}>
          <span className="folder-path">{titles.get(choice) ?? choice}</span>
          <Button
            type="button"
            icon
            size="sm"
            variant="ghost"
            className="icon-button"
            aria-label={`${t("settingsPage.moveUp")} ${titles.get(choice) ?? choice}`}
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
            aria-label={`${t("settingsPage.moveDown")} ${titles.get(choice) ?? choice}`}
            disabled={disabled || index === order.length - 1}
            onClick={() => move(index, 1)}
          >
            <Icon name="chevron" />
          </Button>
        </span>
      ))}
    </span>
  );
}

/** The stored values that are choices (first occurrence), then the choices it left out. */
export function orderedChoiceValues(choices: string[], value: unknown): string[] {
  const choiceSet = new Set(choices);
  const seen = new Set<string>();
  const result: string[] = [];
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      const item = value[i];
      if (typeof item === "string" && choiceSet.has(item) && !seen.has(item)) {
        seen.add(item);
        result.push(item);
      }
    }
  }
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    if (!seen.has(choice)) {
      seen.add(choice);
      result.push(choice);
    }
  }
  return result;
}
