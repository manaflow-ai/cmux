import { useEffect, useMemo } from "react";
import { withAllEdits, isEdited, type ThemeEditMap } from "../../../theme/themeEdits";
import { useColorScheme } from "../colorScheme";
import { useSettingsSelector, useStore } from "../context";
import { ThemePicker, useThemeFavorites } from "../components/ThemePicker";
import { managedOf, valueOf } from "../store";
import { t, text } from "../strings";
import { configThemeColors, terminalThemeColors } from "../themeDefaults";
import { namesForSide, slotName, withSlot } from "../themeSides";
import { formatThemeSpec, parseThemeSpec, themeFor, type ThemeSpec } from "../themeSpec";
import { TextEditor } from "./TextEditor";
import type { EditorProps } from "./types";

const THEME_EDITS_KEY = "appearance.themeEdits";
const THEME_KEY = "appearance.theme";
const APP_THEME_KEY = "appearance.appTheme";
const FOLLOW_TERMINAL = "followTerminal";

/**
 * A `theme` row outside the Theme section (Phase 1 Color scheme and search results): the Theme
 * section's own picker, so a theme is chosen the same way everywhere. appearance.theme is one light
 * and one dark scheme (`themeSides.ts`): the picker lists only the side in effect (the resolved
 * Interface theme) and a pick replaces that slot, keeping the other; with `syncAppTheme`, picking or previewing `appearance.theme` also
 * keeps `appearance.appTheme` on `followTerminal` so chrome and terminals stay in sync.
 */
export function ThemeRowEditor({ row, value, disabled, labelId, syncAppTheme = false }: EditorProps) {
  const store = useStore();
  const side = useColorScheme();
  const allNames = useSettingsSelector((state) => state.domains.themes);
  // Leo, 2026-12-11: "if on dark, show them dark opeions. if on light, show them light options."
  const names = useMemo(
    () => (row.key === THEME_KEY ? namesForSide(allNames, side) : allNames),
    [allNames, row.key, side],
  );
  // Only the theme colors and the color edits: another key's change never re-renders this row.
  const themeColors = useSettingsSelector((state) => state.themeColors);
  const edits = useSettingsSelector((state) => valueOf(state, THEME_EDITS_KEY) as ThemeEditMap | null);
  useEffect(() => void store.loadThemeColors(), [store]);
  const colors = useMemo(() => withAllEdits(themeColors, edits), [themeColors, edits]);
  // The default choice's swatch, as the Theme card draws it: the Ghostty config's colors on the
  // terminal theme, the terminal's resolved theme on the app theme.
  const config = useSettingsSelector((state) => state.host?.theme?.config ?? null);
  const terminalValue = useSettingsSelector((state) => valueOf(state, THEME_KEY));
  const appThemeValue = useSettingsSelector((state) => valueOf(state, APP_THEME_KEY));
  const appThemeManaged = useSettingsSelector((state) => managedOf(state, APP_THEME_KEY));
  const splitAppTheme = Boolean(
    syncAppTheme &&
    row.key === THEME_KEY &&
    typeof appThemeValue === "string" &&
    appThemeValue !== "" &&
    appThemeValue !== FOLLOW_TERMINAL &&
    appThemeManaged === null,
  );
  const starred = useThemeFavorites();
  const configLabel = text(row.default_label) || t("settingsWindow.themeUseConfig");
  const configColors = useMemo(() => {
    const ghostty = configThemeColors(config, colors, side, t("settingsWindow.themeUseConfig"));
    return row.key === THEME_KEY ? ghostty : terminalThemeColors(terminalValue, colors, side, ghostty);
  }, [config, colors, side, row.key, terminalValue]);
  if (allNames.length === 0) return <TextEditor row={row} value={value} disabled={disabled} labelId={labelId} />;
  const stored = typeof value === "string" && value !== row.default ? value : null;
  const spec = stored === null ? null : parseThemeSpec(stored);
  const scheme = row.key === THEME_KEY;
  const current = scheme ? slotName(stored, side) : spec ? themeFor(spec, side, "") || null : null;
  // Another theme row (the App Theme) keeps its own form: a pair replaces the side in effect.
  const picked = (name: string): ThemeSpec =>
    scheme
      ? withSlot(stored, side, name)
      : spec?.kind !== "pair"
        ? { kind: "single", name }
        : side === "light"
          ? { ...spec, light: name }
          : { ...spec, dark: name };
  return (
    <ThemePicker
      value={current}
      names={names}
      colors={colors}
      labelId={labelId}
      disabled={disabled}
      configLabel={configLabel}
      configColors={configColors}
      custom={(name) => isEdited(edits, name)}
      favorites={starred.favorites}
      onToggleFavorite={starred.toggle}
      // The pick replaces the slot in effect; the other keeps what it shows (a single stored name
      // moves to its own side's slot first, as the settings owner migrates it).
      onPick={async (name) => {
        // The theme and the App Theme that follows it go as one write and one reload, so the click
        // commits the preview already on screen instead of reloading twice (Leo 2026-12-11).
        const follow = splitAppTheme ? [{ key: APP_THEME_KEY, value: FOLLOW_TERMINAL }] : undefined;
        if (name)
          return store.set(row.key, formatThemeSpec(picked(name)), follow);
        const result = await store.reset(row.key);
        return follow && result.ok ? store.set(APP_THEME_KEY, FOLLOW_TERMINAL) : result;
      }}
      onPreview={(name, owner) =>
        name
          ? store.preview(
              row.key,
              name,
              owner,
              splitAppTheme ? [{ key: APP_THEME_KEY, value: FOLLOW_TERMINAL }] : undefined,
            )
          : store.previewEnd(row.key, owner)
      }
    />
  );
}
