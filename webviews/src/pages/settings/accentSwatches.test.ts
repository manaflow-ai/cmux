// Appearance > Accent swatch row: Theme is the palette's magenta (else blue, else cyan), so it is
// left out when it repeats a named accent; every named accent always stays choosable.
import { describe, expect, test } from "bun:test";
import type { AccentChoice } from "./components/AccentPicker";
import { APP_ACCENTS, deriveAppTheme, type TerminalColors } from "../../theme/appTheme";
import { distinctSwatches } from "./accentChoices";

const choice = (value: string, swatch: string | null): AccentChoice => ({ value, label: value, art: false, swatch });

const ROW = [
  choice("neutral", "#e6e6e6"),
  choice("theme", "#d16fa4"),
  choice("red", "#ef8a6a"),
  choice("green", "#7ad46a"),
  choice("magenta", "#d16fa4"),
  choice("cyan", "#4f8a9a"),
];

const values = (choices: AccentChoice[]) => choices.map((c) => c.value);

describe("accent swatch row", () => {
  test("a swatch that repeats an earlier color is left out", () => {
    expect(values(distinctSwatches(ROW, "neutral"))).toEqual(["neutral", "red", "green", "magenta", "cyan"]);
  });

  test("a near copy counts as the same color", () => {
    const row = [choice("theme", "#d16fa4"), choice("magenta", "#d272a6")];
    expect(values(distinctSwatches(row, "neutral"))).toEqual(["magenta"]);
  });

  test("the chosen named value stays selectable when it repeats the theme alias", () => {
    expect(values(distinctSwatches(ROW, "magenta"))).toEqual(["neutral", "red", "green", "magenta", "cyan"]);
  });

  test("nearby named accents stay selectable", () => {
    const row = [choice("red", "#d16fa4"), choice("green", "#d272a6")];
    expect(values(distinctSwatches(row, "neutral"))).toEqual(["red", "green"]);
  });

  test("the selected theme alias stays visible", () => {
    expect(values(distinctSwatches(ROW, "theme"))).toEqual(["neutral", "theme", "red", "green", "magenta", "cyan"]);
  });

  test("swatches still loading all stay", () => {
    const row = [choice("theme", null), choice("magenta", null)];
    expect(values(distinctSwatches(row, "neutral"))).toEqual(["theme", "magenta"]);
  });

  // Regression: the row deduplicated by rendered color, so picking Theme hid Magenta (Theme is
  // magenta), and on a palette with no hues Theme matched Neutral and hid it: those values could
  // no longer be chosen. Every named accent stays reachable whatever is selected.
  const PALETTES: Record<string, TerminalColors> = {
    nord: {
      background: "#2e3440",
      foreground: "#d8dee9",
      palette: [
        "#3b4252",
        "#bf616a",
        "#a3be8c",
        "#ebcb8b",
        "#81a1c1",
        "#b48ead",
        "#88c0d0",
        "#e5e9f0",
        "#4c566a",
        "#bf616a",
        "#a3be8c",
        "#ebcb8b",
        "#81a1c1",
        "#b48ead",
        "#8fbcbb",
        "#eceff4",
      ],
    },
    grey: {
      background: "#101010",
      foreground: "#c0c0c0",
      palette: Array.from(
        { length: 16 },
        (_, i) => ["#202020", "#707070", "#808080", "#909090", "#a0a0a0", "#b0b0b0", "#c0c0c0", "#d0d0d0"][i % 8]!,
      ),
    },
  };
  for (const [name, colors] of Object.entries(PALETTES)) {
    test(`every named accent can be chosen on ${name}, whatever is selected`, () => {
      const row = APP_ACCENTS.map((value) => choice(value, deriveAppTheme(colors, value).tokens.accent));
      for (const current of APP_ACCENTS) {
        const shown = values(distinctSwatches(row, current));
        expect(shown).toContain(current);
        for (const value of APP_ACCENTS) if (value !== "theme") expect(shown).toContain(value);
      }
    });
  }
});
