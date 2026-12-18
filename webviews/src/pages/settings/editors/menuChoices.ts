import type { SchemaRow } from "../schema";
import type { SettingsStore } from "../store";
import { t, text } from "../strings";

// Its own .ts file, not MenuEditor.tsx's exports: a component file that also exports helpers loses
// Fast Refresh (scripts/check-refresh-exports.mjs).

/** Composer is the default, including for retired templates such as classic.
 * Picking it clears the override, just as the first-run choice does. */
export const WORK_STYLE_KEY = "tabs.newTabTemplate";
const COMPOSER = "minimal";

/** A menu row's shown value and its choices, as MenuEditor and its face (EditorFace) draw them. */
export function menuChoices(
  row: SchemaRow,
  value: unknown,
): { selected: string; options: { value: string; label: string }[] } {
  if (row.key === WORK_STYLE_KEY) {
    return {
      selected: value === "terminal" ? "terminal" : COMPOSER,
      options: (row.choices ?? []).map((choice) => ({
        value: choice.value,
        label: choice.value === COMPOSER ? t("newTab.template.composer") : text(choice.title),
      })),
    };
  }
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
  if (row.key === WORK_STYLE_KEY && next === COMPOSER) {
    void store.reset(row.key);
    return;
  }
  void (next === "" ? store.reset(row.key) : store.set(row.key, next));
}
