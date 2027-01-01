// What Settings > Appearance's undo stack records: which keys a change touches, their states read
// from the page's settings, and the label the Undo and Redo buttons name.
import type { KeyState, TargetState, ThemeState } from "./appearanceHistory";
import { categoryById, categoryRows } from "./categories";
import { displayNumber, unitLabel } from "./format";
import { rowsByKey, type LocalizedText } from "./schema";
import type { SettingsState } from "./store";
import { t, text } from "./strings";

/** The Settings pages whose rows the stack records and that show its Undo bar: Appearance (which
 * draws the theme studio, the background picker and density) and Sidebar (every row of it was
 * Appearance's before the pages split). */
// Theme and Personalization are no categories: Appearance holds both (an unknown id would read as General).
export const APPEARANCE_CATEGORIES: readonly string[] = ["appearance", "sidebar"];

/** The look rows that left Appearance for a page of mixed rows (Tabs and Panes, Terminal): the stack
 * still records them and Reset to Defaults still resets them, as before the split, while the
 * behavior rows beside them (new tab position, focus follows mouse) stay out of it. */
const MOVED_LOOK_KEYS: readonly string[] = [
  "appearance.chromeStyle",
  "layout.paneSeparation",
  "layout.panePadding",
  "layout.paneCornerRadius",
  "layout.cornerPadding",
  "layout.paneBorder",
  "layout.paneBorderColor",
  "layout.paneBorderWidth",
  "focusRing.enabled",
  "focusRing.style",
  "focusRing.contrast",
  "focusRing.color",
  "focusRing.width",
  "focusRing.showWhenSinglePane",
  "terminal.fontFamily",
  "terminal.fontSize",
];

/** Appearance keys the page no longer shows that the app still loads (#22379): a value someone
 * set still applies, so Reset to Defaults resets it too, the only way Settings can put it back. */
const RETIRED_APPEARANCE_KEYS: readonly string[] = ["appearance.glassTransparency", "appearance.backdropArt"];

/** Appearance keys that are no look of their own: what each background mode last showed and the
 * backgrounds shown before, kept so switching can go back. Undo, Restore How It Was and Reset to Defaults leave it alone, and a
 * write to it is no step of the stack. */
export const UNTRACKED_KEYS: ReadonlySet<string> = new Set([
  "appearance.backgroundMemory",
  "appearance.backgroundRecents",
]);

let tracked: ReadonlySet<string> | null = null;
function trackedKeys(): ReadonlySet<string> {
  if (!tracked) {
    const next = new Set<string>();
    for (const id of APPEARANCE_CATEGORIES) {
      for (const row of categoryRows(id)) {
        if (!row.page_hidden && !UNTRACKED_KEYS.has(row.key)) next.add(row.key);
      }
    }
    for (const key of MOVED_LOOK_KEYS) next.add(key);
    for (const key of RETIRED_APPEARANCE_KEYS) next.add(key);
    tracked = next;
  }
  return tracked;
}

/** Keys a write to the key also changes (`WindowBackgroundSetting.linkedEdits` on the host):
 * Opacity in Ghostty mode names the Material, and Material's reset removes Opacity. */
const LINKED: Readonly<Record<string, readonly string[]>> = {
  "appearance.backgroundOpacity": ["appearance.backgroundBlur"],
  "appearance.backgroundBlur": ["appearance.backgroundOpacity"],
};

/** Whether a write to `key` is an appearance change. */
export function tracksAppearance(key: string): boolean {
  return trackedKeys().has(key);
}

/** `keys` with the keys their writes also change, each once. */
export function withLinked(keys: readonly string[]): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const key of keys) {
    if (!seen.has(key)) {
      seen.add(key);
      out.push(key);
    }
    const linked = LINKED[key];
    if (linked) {
      for (const extra of linked) {
        if (!seen.has(extra)) {
          seen.add(extra);
          out.push(extra);
        }
      }
    }
  }
  return out;
}

/** Every key Settings > Appearance edits (Reset to defaults and the opened-with snapshot). */
export function appearanceKeys(): string[] {
  return [...trackedKeys()];
}

/** One card of an appearance page that Reset <card> resets alone: a group of the schema's page
 * layout, by its title, with the keys of it the undo stack records. */
export type AppearanceArea = { key: string; title: LocalizedText; keys: string[] };

/** The cards an appearance page offers a reset for, in page order: its own groups (Appearance
 * draws the theme, background, density and library cards since Personalization folded into it).
 * A card with no recorded key is left out: nothing of it is undoable here. */
export function appearanceAreas(categoryId: string): AppearanceArea[] {
  const groups = categoryById(categoryId).groups;
  const out: AppearanceArea[] = [];
  for (const group of groups) {
    // What each background mode last showed (appearance.backgroundMemory) is no look: a card
    // reset leaves it, as Undo and Reset to Defaults do.
    const keys: string[] = [];
    for (const row of group.rows) {
      if (tracksAppearance(row.key)) keys.push(row.key);
    }
    if (keys.length > 0) out.push({ key: group.key, title: group.title, keys });
  }
  return out;
}

/** The keys' states as the page has them now. */
export function captureKeys(state: SettingsState, keys: readonly string[]): KeyState[] {
  const out: KeyState[] = [];
  for (const key of keys) {
    const row = state.rows.get(key);
    if (row) out.push({ kind: "setting", key, value: row.value, customized: row.customized });
  }
  return out;
}

/** Each theme level of the active window, as the host lists them. */
export function captureThemes(state: SettingsState): ThemeState[] {
  const theme = state.host?.theme;
  if (!theme?.levels.length) return [];
  const out: ThemeState[] = [];
  for (const level of theme.levels) out.push({ kind: "theme", level, spec: theme.current[level] ?? null });
  return out;
}

/** The state of every appearance target: the opened-with snapshot and Reset's starting point. */
export function captureAppearance(state: SettingsState): TargetState[] {
  const out: TargetState[] = [];
  for (const key of trackedKeys()) {
    const row = state.rows.get(key);
    if (row) out.push({ kind: "setting", key, value: row.value, customized: row.customized });
  }
  const theme = state.host?.theme;
  if (theme?.levels) {
    for (let i = 0; i < theme.levels.length; i += 1) {
      const level = theme.levels[i]!;
      out.push({ kind: "theme", level, spec: theme.current[level] ?? null });
    }
  }
  return out;
}

/** What a target's state shows, in the page's language ("Shuffle Paintings", "45 %", "Default"). */
export function stateText(state: SettingsState, target: TargetState): string {
  if (target.kind === "theme") return target.spec ?? t("settingsPage.history.ghosttyTheme");
  if (target.kind === "workspace") {
    if (target.field === "opacity")
      return target.value === null
        ? t("settingsWindow.backdropPicker.workspaceOpacityFollowsAll")
        : valueTitle(state, "appearance.backgroundOpacity", target.value);
    return target.value === null
      ? t("settingsWindow.backdropPicker.followAll")
      : valueTitle(state, "appearance.background", target.value);
  }
  const row = rowsByKey.get(target.key);
  if (!row) return String(target.value ?? "");
  const value = target.customized ? target.value : null;
  if (value === null || value === undefined) {
    return row.default_label ? text(row.default_label) : defaultText(state, target.key, row.default);
  }
  return valueTitle(state, target.key, value);
}

function defaultText(state: SettingsState, key: string, value: unknown): string {
  if (value === null || value === undefined) return t("settingsPage.history.default");
  return valueTitle(state, key, value);
}

function valueTitle(state: SettingsState, key: string, value: unknown): string {
  const row = rowsByKey.get(key);
  const choices = row?.choices;
  if (choices) {
    for (let i = 0; i < choices.length; i += 1) {
      if (choices[i]!.value === value) return text(choices[i]!.title);
    }
  }
  // A background the schema lists no choice for: a picture of the host's grid, by its title.
  if (typeof value === "string") {
    const backdrops = state.host?.backdrops;
    if (backdrops) {
      for (let i = 0; i < backdrops.length; i += 1) {
        if (backdrops[i]!.id === value) return backdrops[i]!.title;
      }
    }
  }
  if (typeof value === "number") {
    const unit = unitLabel(row?.range);
    return unit ? `${displayNumber(value, row?.range)} ${unit}` : displayNumber(value, row?.range);
  }
  if (typeof value === "boolean") return value ? t("settingsPage.history.on") : t("settingsPage.history.off");
  if (typeof value === "string") return value;
  return JSON.stringify(value);
}

/** The title of a target: its row's title, Theme for a theme level, This Workspace (<name>) for a
 * workspace's own background and Opacity over Art for its tint. */
export function targetTitle(target: TargetState): string {
  if (target.kind === "theme") return t("settingsPage.history.theme");
  if (target.kind === "workspace")
    return target.field === "value"
      ? t("settingsWindow.backdropPicker.thisWorkspace", target.title)
      : t("settingsWindow.backdropPicker.workspaceOpacity");
  const row = rowsByKey.get(target.key);
  return row ? text(row.title) : target.key;
}

/** "Background → Shuffle Paintings": the first change's title and new state. A change that also
 * moved a linked key is named by the key the person moved (the first). */
export function changeLabel(state: SettingsState, after: TargetState): string {
  return t("settingsPage.history.change", targetTitle(after), stateText(state, after));
}

/** Who made a change in the durable history, as the Undo button names it ("an agent"). */
function originText(origin: string): string {
  switch (origin) {
    case "mcp":
      return t("settingsPage.history.byAgent");
    case "cli":
    case "script":
      return t("settingsPage.history.byCli");
    case "file":
      return t("settingsPage.history.byFileEdit");
    case "remote":
      return t("settingsPage.history.byOtherDevice");
    default:
      return t("settingsPage.history.byYou");
  }
}

/** "Opacity (by an agent)": a durable history change the page did not make, by its first row's
 * title and who made it. */
export function durableLabel(entry: { keys: readonly string[]; origin: string }): string {
  let row;
  for (let i = 0; i < entry.keys.length; i += 1) {
    const candidate = rowsByKey.get(entry.keys[i]!);
    if (candidate) {
      row = candidate;
      break;
    }
  }
  const title = row ? text(row.title) : (entry.keys[0] ?? t("settingsPage.history.settingsChange"));
  return t("settingsPage.history.changeBy", title, originText(entry.origin));
}
