// Appearance > Accent swatch row: each color once. Theme is the palette's magenta (else blue, else
// cyan), so without this the row showed two identical pinks.
import { describe, expect, test } from "bun:test";
import type { AccentChoice } from "./components/AccentPicker";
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
    expect(values(distinctSwatches(ROW, "neutral"))).toEqual(["neutral", "theme", "red", "green", "cyan"]);
  });

  test("a near copy counts as the same color", () => {
    const row = [choice("theme", "#d16fa4"), choice("magenta", "#d272a6")];
    expect(values(distinctSwatches(row, "neutral"))).toEqual(["theme"]);
  });

  test("the chosen value always shows, in the place of its copy", () => {
    expect(values(distinctSwatches(ROW, "magenta"))).toEqual(["neutral", "magenta", "red", "green", "cyan"]);
  });

  test("swatches still loading all stay", () => {
    const row = [choice("theme", null), choice("magenta", null)];
    expect(values(distinctSwatches(row, "neutral"))).toEqual(["theme", "magenta"]);
  });
});
