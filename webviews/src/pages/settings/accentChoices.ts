// The choices of appearance.accent with the color each gives the app theme, for the accent popup.
import { APP_ACCENTS, deriveAppTheme, type AppAccent, type TerminalColors } from "../../theme/appTheme";
import { parseHex, toOklch } from "../../theme/color";
import type { AccentChoice } from "./components/AccentPicker";
import type { SchemaRow } from "./schema";
import { text } from "./strings";

/** Art Color's value (Swift `AccentSetting.artID`): the hue of the art a window shows. */
export const ART_ACCENT = "art";

const isAppAccent = (value: string): value is AppAccent => (APP_ACCENTS as readonly string[]).includes(value);

/** Each schema choice of `row` (appearance.accent) with its swatch on `source`, the app theme's colors. */
export function accentChoices(row: SchemaRow, source: TerminalColors | undefined): AccentChoice[] {
  return (row.choices ?? []).map((choice) => ({
    value: choice.value,
    label: text(choice.title),
    art: choice.value === ART_ACCENT,
    swatch: source && isAppAccent(choice.value) ? deriveAppTheme(source, choice.value).tokens.accent : null,
  }));
}

/** OKLab distance under which two swatches read as one color (Theme is the palette's magenta, blue
 * or cyan, so it is nearly always a copy of one named hue). */
export const SAME_SWATCH_DISTANCE = 0.05;

function oklab(hex: string): [number, number, number] | null {
  const rgb = parseHex(hex);
  if (!rgb) return null;
  const { l, c, h } = toOklch(rgb);
  const rad = (h * Math.PI) / 180;
  return [l, c * Math.cos(rad), c * Math.sin(rad)];
}

/** `choices` with the theme alias removed when it repeats a named accent. Named accents remain
 * independently selectable even when contrast fitting makes their rendered colors close: the
 * setting value is the choice, not the final swatch color. The chosen theme value always shows.
 * Choices with no swatch yet (theme colors still loading) all stay. */
export function distinctSwatches(choices: readonly AccentChoice[], current: string): AccentChoice[] {
  const theme = choices.find((choice) => choice.value === "theme");
  if (!theme || theme.value === current || !theme.swatch) return [...choices];
  const themeLab = oklab(theme.swatch);
  const repeatsNamedAccent =
    themeLab !== null &&
    choices.some((choice) => {
      if (choice.value === "theme" || !choice.swatch) return false;
      const lab = oklab(choice.swatch);
      return lab !== null && Math.hypot(...lab.map((v, i) => v - themeLab[i]!)) < SAME_SWATCH_DISTANCE;
    });
  return repeatsNamedAccent ? choices.filter((choice) => choice.value !== "theme") : [...choices];
}
