// deriveAppTheme is pure and Settings > Appearance calls it on every render of the theme studio
// (and once per accent for the accent swatches), so a theme's tokens are derived once and shared.
import { describe, expect, test } from "bun:test";
import { APP_ACCENTS, deriveAppTheme, type TerminalColors } from "./appTheme";

const palette = [
  "#282c34",
  "#e06c75",
  "#98c379",
  "#e5c07b",
  "#61afef",
  "#c678dd",
  "#56b6c2",
  "#abb2bf",
  "#5c6370",
  "#e06c75",
  "#98c379",
  "#e5c07b",
  "#61afef",
  "#c678dd",
  "#56b6c2",
  "#ffffff",
];
const colors = (overrides: Partial<TerminalColors> = {}): TerminalColors => ({
  background: "#282c34",
  foreground: "#abb2bf",
  palette,
  ...overrides,
});

describe("deriveAppTheme cache", () => {
  test("the same colors and accent give the same derived theme, from a fresh object too", () => {
    for (const accent of APP_ACCENTS) {
      const first = deriveAppTheme(colors(), accent);
      expect(deriveAppTheme(colors(), accent)).toBe(first);
      expect(deriveAppTheme({ ...colors(), palette: [...palette] }, accent)).toBe(first);
    }
  });

  test("any color the derivation reads, or the accent, gives a new theme", () => {
    const base = deriveAppTheme(colors(), "blue");
    expect(deriveAppTheme(colors(), "red")).not.toBe(base);
    expect(deriveAppTheme(colors({ background: "#1e1e1e" }), "blue")).not.toBe(base);
    expect(deriveAppTheme(colors({ foreground: "#eeeeee" }), "blue")).not.toBe(base);
    expect(deriveAppTheme(colors({ accent: "#ff8800" }), "blue")).not.toBe(base);
    const changed = [...palette];
    changed[4] = "#0000ff";
    expect(deriveAppTheme(colors({ palette: changed }), "blue")).not.toBe(base);
    expect(deriveAppTheme(colors({ background: "#1e1e1e" }), "blue").tokens).not.toEqual(base.tokens);
  });

  test("a shared theme cannot be changed by one of its readers", () => {
    const theme = deriveAppTheme(colors(), "neutral");
    expect(Object.isFrozen(theme)).toBe(true);
    expect(Object.isFrozen(theme.tokens)).toBe(true);
  });

  test("the cache is bounded: a theme not asked for in a while is derived again, equal", () => {
    const first = deriveAppTheme(colors({ background: "#101010" }), "neutral");
    for (let i = 0; i < 200; i++) deriveAppTheme(colors({ background: `#${(0x200000 + i).toString(16)}` }), "neutral");
    const again = deriveAppTheme(colors({ background: "#101010" }), "neutral");
    expect(again).not.toBe(first);
    expect(again).toEqual(first);
  });
});
