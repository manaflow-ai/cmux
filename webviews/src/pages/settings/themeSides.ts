// One color scheme for light and one for dark (Leo, 2026-12-11: "when on light, the subset of themes
// are light themes. when on dark, the subset of themes ins dark."). appearance.theme stores both as
// `light:<Light>,dark:<Dark>`; the side in effect is the resolved appearance (Interface theme, System
// following macOS). The settings owner (Rust, cmux-config `theme_sides.rs`) classifies the shipped
// themes into schemas/theme/theme-sides.json, migrates a single stored name and places a single-name
// write in its slot; this file reads the same table so the picker lists one side, and writes the pair.
import sides from "../../../../schemas/theme/theme-sides.json";
import { DEFAULT_DARK, DEFAULT_LIGHT } from "./themeDefaults";
import { parseThemeSpec, type ThemeSpec } from "./themeSpec";

export type Side = "light" | "dark";

const table = new Map<string, Side>([
  ...sides.light.map((name): [string, Side] => [name, "light"]),
  ...sides.dark.map((name): [string, Side] => [name, "dark"]),
]);

/** The side of a theme cmux ships; null for one it does not (a user's own theme file). */
export function themeSide(name: string): Side | null {
  return table.get(name) ?? null;
}

/** The names a Color scheme picker lists on `side`: that side's themes, and the user's own themes
 * (no known side) on both. */
export function namesForSide(names: readonly string[], side: Side): string[] {
  return names.filter((name) => (themeSide(name) ?? side) === side);
}

/** The two slots a stored value means (Rust `Slots::from_spec`): a pair as written; one name in the
 * slot its side says with the other side's default; a name of no known side on both; unset, both
 * defaults. */
export function slotsOf(value: unknown): { light: string; dark: string } {
  const spec = parseThemeSpec(value);
  if (!spec) return { light: DEFAULT_LIGHT, dark: DEFAULT_DARK };
  if (spec.kind === "pair") return { light: spec.light, dark: spec.dark };
  const side = themeSide(spec.name);
  if (side === "dark") return { light: DEFAULT_LIGHT, dark: spec.name };
  if (side === "light") return { light: spec.name, dark: DEFAULT_DARK };
  return { light: spec.name, dark: spec.name };
}

/** The pair stored after picking `name` on `side`: the other slot keeps what it shows now. */
export function withSlot(value: unknown, side: Side, name: string): ThemeSpec {
  const slots = slotsOf(value);
  return { kind: "pair", ...slots, [side]: name };
}

/** The scheme in effect on `side` for a stored value (null when unset: the Ghostty config's). */
export function slotName(value: unknown, side: Side): string | null {
  return parseThemeSpec(value) ? slotsOf(value)[side] : null;
}
