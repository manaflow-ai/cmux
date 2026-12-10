import type { SchemaRow } from "../schema";
import type { SettingsStore } from "../store";
import { text } from "../strings";

// Its own .ts file, not MenuEditor.tsx's exports: a component file that also exports helpers loses
// Fast Refresh (scripts/check-refresh-exports.mjs).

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
