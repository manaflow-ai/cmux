import { useEffect, useMemo } from "react";
import type { GhosttyTheme } from "../../../theme/ghosttyTheme";
import { withAllEdits, type ThemeEditMap } from "../../../theme/themeEdits";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { accentChoices, distinctSwatches } from "../accentChoices";
import { useColorScheme } from "../colorScheme";
import { useSettingsSelector, useStore } from "../context";
import { valueOf } from "../store";
import { parseThemeSpec, themeFor } from "../themeSpec";
import type { EditorProps } from "./types";

/** Sensible fallback dot fills before Ghostty theme colors finish loading. */
const FALLBACK_SWATCH: Readonly<Record<string, string>> = {
  neutral: "linear-gradient(135deg, #c4c6cf 0%, #7d808d 100%)", // colour-allow: fallback accent swatch while theme loads
  theme: "#5e6ad2", // colour-allow: fallback accent swatch while theme loads
  blue: "hsl(217 91% 60%)", // colour-allow: fallback accent swatch while theme loads
  cyan: "#06b6d4", // colour-allow: fallback accent swatch while theme loads
  green: "#22c55e", // colour-allow: fallback accent swatch while theme loads
  yellow: "#eab308", // colour-allow: fallback accent swatch while theme loads
  red: "#ef4444", // colour-allow: fallback accent swatch while theme loads
  magenta: "#d946ef", // colour-allow: fallback accent swatch while theme loads
};

/** The theme the app takes its tokens from: appearance.appTheme's, else the terminal theme's. */
function appSourceName(theme: unknown, appTheme: unknown, side: "dark" | "light"): string | null {
  const app = typeof appTheme === "string" && appTheme !== "followTerminal" ? parseThemeSpec(appTheme) : null;
  const spec = app ?? parseThemeSpec(theme);
  return spec ? themeFor(spec, side, "") || null : null;
}

/**
 * appearance.accent: inline color swatches (Lab parity), derived live from the active app theme
 * with crisp fallbacks while theme colors load.
 */
export function AccentRowEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const side = useColorScheme();
  const name = useSettingsSelector((state) =>
    appSourceName(valueOf(state, "appearance.theme"), valueOf(state, "appearance.appTheme"), side),
  );
  const themeColors = useSettingsSelector((state) => state.themeColors);
  const edits = useSettingsSelector((state) => valueOf(state, "appearance.themeEdits") as ThemeEditMap | null);
  const config = useSettingsSelector((state) => state.host?.theme?.config ?? null);
  useEffect(() => void store.loadThemeColors(), [store]);
  const source: GhosttyTheme | undefined = useMemo(() => {
    const colors = withAllEdits(themeColors, edits);
    return (name ? colors?.get(name) : undefined) ?? config ?? undefined;
  }, [name, themeColors, edits, config]);
  const current = typeof value === "string" ? value : String(row.default ?? "");
  // Theme is the palette's magenta, blue or cyan, so it is left out when it repeats a named hue;
  // named accents always stay, even when they render alike. A theme with its own accent gives every choice that one color: then all choices stay, so the
  // value that applies after a theme change can still be set.
  const choices = useMemo(() => {
    const all = accentChoices(row, source).filter((choice) => !choice.art);
    return source?.accent ? all : distinctSwatches(all, current);
  }, [row, source, current]);
  const pick = (next: string) => void (next === row.default ? store.reset(row.key) : store.set(row.key, next));

  return (
    /* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role */
    <div className="swatches" role="group" aria-labelledby={labelId} data-accent-swatches="">
      {choices.map((choice) => {
        const background = choice.swatch ?? FALLBACK_SWATCH[choice.value] ?? "#7d808d"; // colour-allow: fallback neutral swatch while theme loads
        const active = choice.value === current;
        return (
          <Tooltip key={choice.value} label={choice.label}>
            <Button
              bare
              className="swatch"
              aria-pressed={active}
              aria-label={choice.label}
              data-accent-option={choice.value}
              style={{ background }}
              disabled={disabled}
              onClick={() => {
                if (!active) pick(choice.value);
              }}
            />
          </Tooltip>
        );
      })}
    </div>
  );
}
