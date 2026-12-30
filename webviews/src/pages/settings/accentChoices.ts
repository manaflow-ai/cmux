// The choices of appearance.accent with the color each gives the app theme, for the accent popup.
import { APP_ACCENTS, deriveAppTheme, type AppAccent, type TerminalColors } from "../../theme/appTheme";
import { parseHex, toOklch } from "../../theme/color";
import type { AccentChoice } from "./components/AccentPicker";
import type { SchemaRow } from "./schema";
import { text } from "./strings";

/** Art Color's value (Swift `AccentSetting.artID`): the hue of the art a window shows. */
export const ART_ACCENT = "art";

const APP_ACCENT_SET: ReadonlySet<string> = new Set(APP_ACCENTS);
const isAppAccent = (value: string): value is AppAccent => APP_ACCENT_SET.has(value);

/** Each schema choice of `row` (appearance.accent) with its swatch on `source`, the app theme's colors. */
export function accentChoices(row: SchemaRow, source: TerminalColors | undefined): AccentChoice[] {
  const choices = row.choices;
  if (!choices || choices.length === 0) return [];
  const out: AccentChoice[] = [];
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    out.push({
      value: choice.value,
      label: text(choice.title),
      art: choice.value === ART_ACCENT,
      swatch: source && isAppAccent(choice.value) ? deriveAppTheme(source, choice.value).tokens.accent : null,
    });
  }
  return out;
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
  let theme: AccentChoice | undefined;
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    if (choice.value === "theme") {
      theme = choice;
      break;
    }
  }
  if (!theme || theme.value === current || !theme.swatch) return choices.slice();
  const themeLab = oklab(theme.swatch);
  let repeatsNamedAccent = false;
  if (themeLab !== null) {
    for (let i = 0; i < choices.length; i += 1) {
      const choice = choices[i]!;
      if (choice.value === "theme" || !choice.swatch) continue;
      const lab = oklab(choice.swatch);
      if (
        lab !== null &&
        Math.hypot(lab[0] - themeLab[0], lab[1] - themeLab[1], lab[2] - themeLab[2]) < SAME_SWATCH_DISTANCE
      ) {
        repeatsNamedAccent = true;
        break;
      }
    }
  }
  if (!repeatsNamedAccent) return choices.slice();
  const out: AccentChoice[] = [];
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    if (choice.value !== "theme") out.push(choice);
  }
  return out;
}
