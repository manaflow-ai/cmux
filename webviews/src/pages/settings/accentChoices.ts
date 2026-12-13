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

/** `choices` with each color once: a swatch that reads as an earlier one is left out, but the
 * chosen value (`current`) always shows, in place of the copy it matches. Choices with no swatch
 * yet (theme colors still loading) all stay. */
export function distinctSwatches(choices: readonly AccentChoice[], current: string): AccentChoice[] {
  const kept: { choice: AccentChoice; lab: [number, number, number] | null }[] = [];
  for (const choice of choices) {
    const lab = choice.swatch ? oklab(choice.swatch) : null;
    const copy = lab
      ? kept.findIndex(
          (other) => other.lab !== null && Math.hypot(...other.lab.map((v, i) => v - lab[i]!)) < SAME_SWATCH_DISTANCE,
        )
      : -1;
    if (copy === -1) kept.push({ choice, lab });
    else if (choice.value === current) kept.splice(copy, 1, { choice, lab });
  }
  return kept.map((entry) => entry.choice);
}
