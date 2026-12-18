import type { SchemaRow } from "../schema";
import type { SettingsStore } from "../store";
import { text } from "../strings";

// Its own .ts file, not MenuEditor.tsx's exports: a component file that also exports helpers loses
// Fast Refresh (scripts/check-refresh-exports.mjs).

/** Work Style (`tabs.newTabTemplate`): Terminals is `terminal` (Cmd-T opens a terminal); every other
 * value, unset or a retired template such as `classic`, is GUI (`minimal`, Cmd-T opens the New Tab
 * page). GUI clears the key, as the first run's Make cmux Yours does for Agents First. */
export const WORK_STYLE_KEY = "tabs.newTabTemplate";
const GUI = "minimal";

/** A menu row's shown value and its choices, as MenuEditor and its face (EditorFace) draw them. */
export function menuChoices(
  row: SchemaRow,
  value: unknown,
): { selected: string; options: { value: string; label: string }[] } {
  if (row.key === WORK_STYLE_KEY) {
    return {
      selected: value === "terminal" ? "terminal" : GUI,
      options: (row.choices ?? []).map((choice) => ({ value: choice.value, label: text(choice.title) })),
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
  if (row.key === WORK_STYLE_KEY && next === GUI) {
    void store.reset(row.key);
    return;
  }
  void (next === "" ? store.reset(row.key) : store.set(row.key, next));
}
