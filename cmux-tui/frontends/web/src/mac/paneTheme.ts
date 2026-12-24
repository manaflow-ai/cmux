// The agent pane's theme from the terminal theme, by the roles the Mac gives it
// (CmuxNextAgentPane/AgentPaneTheme.swift): the pane sits on the terminal's own background and its
// accent is the foreground.
import type { ITheme } from "ghostty-web";

type RGB = [number, number, number];
const parse = (hex: string): RGB | null => {
  const digits = /^#([0-9a-f]{6})$/i.exec(hex)?.[1];
  return digits ? ([0, 2, 4].map((at) => Number.parseInt(digits.slice(at, at + 2), 16)) as RGB) : null;
};
const hex = (color: RGB) => `#${color.map((part) => Math.round(part).toString(16).padStart(2, "0")).join("")}`;

export function paneTheme(theme: ITheme | null): Record<string, unknown> {
  const ground = parse(theme?.background ?? "") ?? [39, 40, 34];
  const ink = parse(theme?.foreground ?? "") ?? [253, 255, 241];
  const mix = (share: number) => hex(ground.map((part, index) => part + (ink[index] - part) * share) as RGB);
  const isDark = ground[0] * 0.299 + ground[1] * 0.587 + ground[2] * 0.114 < 128;
  return {
    isDark,
    pageBackground: hex(ground),
    surfaceBackground: hex(ground),
    surfaceElevatedBackground: mix(0.08),
    inputBackground: mix(0.06),
    border: mix(0.13),
    borderStrong: mix(0.22),
    text: mix(0.95),
    mutedText: mix(0.66),
    softText: mix(0.52),
    accent: hex(ink),
    onAccent: hex(ground),
    accentSoft: mix(0.14),
    accentText: hex(ground),
    danger: theme?.red ?? "#ff6b6b",
    warning: theme?.yellow ?? "#e6b450",
    success: theme?.green ?? "#4cc38a",
    shadow: isDark ? "#00000088" : "#00000022",
  };
}
