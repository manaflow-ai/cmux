import type { SchemaRow } from "../schema";
import type { SettingsStore } from "../store";
import { t, text } from "../strings";

// Its own .ts file, not MenuEditor.tsx's exports: a component file that also exports helpers loses
// Fast Refresh (scripts/check-refresh-exports.mjs).

/** The default work style is Chat, including for retired templates such as classic.
 * Picking it clears the override, just as the first-run choice does. */
export const WORK_STYLE_KEY = "tabs.newTabTemplate";
const CHAT = "minimal";

/** A menu row's shown value and its choices, as MenuEditor and its face (EditorFace) draw them. */
export function menuChoices(
  row: SchemaRow,
  value: unknown,
): { selected: string; options: { value: string; label: string }[] } {
  if (row.key === WORK_STYLE_KEY) {
    return {
      selected: value === "terminal" ? "terminal" : CHAT,
      options: (row.choices ?? []).map(({ value }) => ({
        value,
        label: value === "terminal" ? t("settings.section.terminal") : t("settings.category.chat"),
      })),
    };
  }
  const unset = value === null || value === undefined;
  const hideUnset = row.key === "appearance.backgroundBlur";
  const options: { value: string; label: string }[] = [];
  if (row.default === null && !hideUnset) options.push({ value: "", label: text(row.default_label) });
  if (row.choices) {
    for (let i = 0; i < row.choices.length; i += 1) {
      const choice = row.choices[i]!;
      options.push({ value: choice.value, label: text(choice.title) });
    }
  }
  return {
    selected: unset ? (hideUnset ? "none" : "") : String(value),
    options,
  };
}

/** A menu row's pick: the unset choice resets the row. */
export function pickMenuChoice(store: SettingsStore, row: SchemaRow, next: string): void {
  if (row.key === WORK_STYLE_KEY && next === CHAT) {
    void store.reset(row.key);
    return;
  }
  void (next === "" ? store.reset(row.key) : store.set(row.key, next));
}
