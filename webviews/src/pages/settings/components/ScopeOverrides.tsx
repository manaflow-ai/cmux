// P4: a narrower scope's theme shows inline on the theme setting ("Overridden in this workspace by
// Dracula · Reset") instead of space/workspace tabs. The scopes are the host's theme levels of the
// active window; Reset runs the level's clear action (the palette's path). A space or workspace
// theme colors its window's chrome too, so with an App Theme set its note says it replaces that as
// well. A terminal has no theme of its own: it takes its workspace's.
import type { ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { useColorScheme } from "../colorScheme";
import { deepEqual, useRowState, useSettingsSelector, useStore } from "../context";
import { Icon } from "../icons";
import type { ThemeLevel } from "../ops";
import { t } from "../strings";
import { parseThemeSpec, themeFor } from "../themeSpec";

function overriddenText(level: ThemeLevel, theme: string, appTheme: boolean): string | null {
  if (level === "room")
    return t(appTheme ? "settingsPage.theme.overriddenSpaceApp" : "settingsPage.theme.overriddenSpace", theme);
  if (level === "workspace")
    return t(appTheme ? "settingsPage.theme.overriddenWorkspaceApp" : "settingsPage.theme.overriddenWorkspace", theme);
  return null;
}

export function ScopeOverrides() {
  const store = useStore();
  const connected = useSettingsSelector((s) => s.connected);
  const theme = useSettingsSelector((s) => s.host?.theme, deepEqual);
  const app = useRowState("appearance.appTheme").value;
  // A level's spec may be a light/dark pair (`light:X,dark:Y`): the note names the scheme it shows
  // on the side in effect, as appearance.theme's own row does (#80076), not the raw pair. A single
  // name colors that scope in light and dark alike, so it is named as stored.
  const side = useColorScheme();
  if (!theme) return null;
  const appTheme = typeof app === "string" && app !== "followTerminal";
  const rows: ReactNode[] = [];
  for (let i = 0; i < theme.levels.length; i += 1) {
    const level = theme.levels[i]!;
    const stored = theme.current[level];
    const name = stored ? themeFor(parseThemeSpec(stored), side, stored) : null;
    const label = name ? overriddenText(level, name, appTheme) : null;
    if (!label) continue;
    rows.push(
      <div className="row row-note" key={level} data-override={level}>
        <Icon name="layers" />
        <span className="row-note-text">{label}</span>
        <Button
          type="button"
          variant="ghost"
          size="sm"
          className="link-button"
          disabled={!connected}
          onClick={() => void store.setTheme(level, null)}
        >
          {t("settingsPage.reset")}
        </Button>
      </div>,
    );
  }
  return rows;
}
