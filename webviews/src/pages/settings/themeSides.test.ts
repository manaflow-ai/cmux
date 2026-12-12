import { expect, test } from "bun:test";
import sides from "../../../../schemas/theme/theme-sides.json";
import { formatThemeSpec } from "./themeSpec";
import { namesForSide, slotName, slotsOf, themeSide, withSlot } from "./themeSides";

test("the shipped table classifies both defaults and Leo's schemes", () => {
  expect(themeSide("Apple System Colors")).toBe("dark");
  expect(themeSide("Apple System Colors Light")).toBe("light");
  expect(themeSide("Claude Light")).toBe("light");
  expect(themeSide("Catppuccin Mocha")).toBe("dark");
  // cmux's own themes (Resources/cmux-themes) have a side too, not both.
  expect(themeSide("Clay Orange")).toBe("dark");
  expect(themeSide("Clay Orange Light")).toBe("light");
  expect(themeSide("Soft Blue Light")).toBe("light");
  expect(themeSide("My Own Theme")).toBeNull();
  expect(sides.light.length + sides.dark.length).toBeGreaterThan(600);
});

test("a picker lists one side, and the user's own themes on both", () => {
  const names = ["Catppuccin Latte", "Catppuccin Mocha", "Claude Light", "Nord", "My Own Theme"];
  expect(namesForSide(names, "light")).toEqual(["Catppuccin Latte", "Claude Light", "My Own Theme"]);
  expect(namesForSide(names, "dark")).toEqual(["Catppuccin Mocha", "Nord", "My Own Theme"]);
});

test("a single stored name migrates into its slot; the other gets the default", () => {
  expect(slotsOf("Claude Light")).toEqual({ light: "Claude Light", dark: "Apple System Colors" });
  expect(slotsOf("Catppuccin Mocha")).toEqual({ light: "Apple System Colors Light", dark: "Catppuccin Mocha" });
  expect(slotsOf("My Own Theme")).toEqual({ light: "My Own Theme", dark: "My Own Theme" });
  expect(slotsOf(null)).toEqual({ light: "Apple System Colors Light", dark: "Apple System Colors" });
  expect(slotName(null, "dark")).toBeNull();
  expect(slotName("light:Catppuccin Latte,dark:Nord", "dark")).toBe("Nord");
});

test("a pick edits the slot in effect and keeps the other (Rust placed)", () => {
  expect(formatThemeSpec(withSlot("Claude Light", "dark", "Dracula"))).toBe("light:Claude Light,dark:Dracula");
  expect(formatThemeSpec(withSlot("light:Catppuccin Latte,dark:Nord", "light", "Rose Pine Dawn"))).toBe(
    "light:Rose Pine Dawn,dark:Nord",
  );
  expect(formatThemeSpec(withSlot(undefined, "dark", "Nord"))).toBe("light:Apple System Colors Light,dark:Nord");
});
