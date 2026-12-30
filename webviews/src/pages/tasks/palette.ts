// The terminal theme's 16 ANSI colors as `--tasks-ansi-N` on the page root, each lifted only as far
// as it takes to read on the page (status and label marks are palette indices, decision in
// plans/cmux-next/tasks.md section 8). They follow every host theme change (`cmux-theme`).
import { followHostTerminalTheme, hostTerminalTheme } from "../../appearance";
import { parseHex, toHex } from "../../theme/color";
import { fit } from "../../theme/appTheme";

/** A mark's minimum contrast on the page (WCAG non-text contrast). */
export const MARK_CONTRAST = 3;

const DEFAULT_BACKGROUND = { dark: "#1d1f21", light: "#ffffff" };
const ANSI_KEYS = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15"] as const;
const ANSI_VARS = [
  "--tasks-ansi-0",
  "--tasks-ansi-1",
  "--tasks-ansi-2",
  "--tasks-ansi-3",
  "--tasks-ansi-4",
  "--tasks-ansi-5",
  "--tasks-ansi-6",
  "--tasks-ansi-7",
  "--tasks-ansi-8",
  "--tasks-ansi-9",
  "--tasks-ansi-10",
  "--tasks-ansi-11",
  "--tasks-ansi-12",
  "--tasks-ansi-13",
  "--tasks-ansi-14",
  "--tasks-ansi-15",
] as const;

/** The lifted palette of a terminal theme: index -> hex. */
export function readablePalette(
  palette: Record<string, string> | undefined,
  background: string,
): Record<number, string> {
  const on = parseHex(background);
  const out: Record<number, string> = {};
  if (!palette || !on) return out;
  const targets = [{ on, min: MARK_CONTRAST }];
  for (let index = 0; index < 16; index += 1) {
    const color = parseHex(palette[ANSI_KEYS[index]!] ?? "");
    if (color) out[index] = toHex(fit(color, targets));
  }
  return out;
}

/** Sets the variables now and on every theme change; returns the unsubscribe. */
export function followTasksPalette(root: HTMLElement): () => void {
  return followHostTerminalTheme(() => {
    const theme = hostTerminalTheme();
    const background = theme?.background ?? DEFAULT_BACKGROUND[theme?.type === "light" ? "light" : "dark"];
    const palette = readablePalette(theme?.palette as Record<string, string> | undefined, background);
    const style = root.style;
    for (let index = 0; index < 16; index += 1) {
      const variable = ANSI_VARS[index]!;
      const next = palette[index] ?? "";
      if (style.getPropertyValue(variable) === next) continue;
      if (next) style.setProperty(variable, next);
      else style.removeProperty(variable);
    }
  });
}
