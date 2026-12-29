// Ghostty's theme value (appearance.theme): one theme name, or `light:A,dark:B` for a pair that
// follows the system appearance. The Theme section reads and writes it in this form.

export type ThemeSpec = { kind: "single"; name: string } | { kind: "pair"; light: string; dark: string };

export function parseThemeSpec(value: unknown): ThemeSpec | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (trimmed === "") return null;
  let light: string | undefined;
  let dark: string | undefined;
  let start = 0;
  while (start <= trimmed.length) {
    const comma = trimmed.indexOf(",", start);
    const end = comma < 0 ? trimmed.length : comma;
    const part = trimmed.slice(start, end).trim();
    const lower = part.toLowerCase();
    if (light === undefined && lower.startsWith("light:")) light = part.slice(6).trim();
    if (dark === undefined && lower.startsWith("dark:")) dark = part.slice(5).trim();
    if (comma < 0) break;
    start = comma + 1;
  }
  if (light !== undefined || dark !== undefined) return { kind: "pair", light: light ?? dark!, dark: dark ?? light! };
  return { kind: "single", name: trimmed };
}

export function formatThemeSpec(spec: ThemeSpec): string {
  return spec.kind === "single" ? spec.name : `light:${spec.light},dark:${spec.dark}`;
}

/** The theme name the spec shows in `scheme`. */
export function themeFor(spec: ThemeSpec | null, scheme: "light" | "dark", fallback: string): string {
  if (!spec) return fallback;
  return spec.kind === "single" ? spec.name : spec[scheme];
}
