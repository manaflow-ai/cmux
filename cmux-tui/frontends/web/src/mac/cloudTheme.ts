// The Mac's web theme (CmuxNextDesign/Windows/WebTheme.swift) from the terminal theme, by the shares
// its tokens have: the page sits on the terminal's own background and its accent is the text color.
import type { ITheme } from "ghostty-web";

const NAMES = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"] as const;
type Name = (typeof NAMES)[number];
const bright = (name: Name) => `bright${name[0].toUpperCase()}${name.slice(1)}` as `bright${Capitalize<Name>}`;

export function cloudTheme(theme: ITheme | null) {
  const ground = theme?.background ?? "#272822";
  const ink = theme?.foreground ?? "#fdfff1";
  const parts = [1, 3, 5].map((at) => Number.parseInt(ground.slice(at, at + 2), 16));
  const isDark = parts[0] * 0.299 + parts[1] * 0.587 + parts[2] * 0.114 < 128;
  const solid = (share: number) => `color-mix(in srgb, ${ink} ${share}%, ${ground})`;
  const clear = (share: number) => `color-mix(in srgb, ${ink} ${share}%, transparent)`;
  const selection = theme?.selectionBackground ?? solid(28);
  const palette = Object.fromEntries(
    [...NAMES, ...NAMES.map(bright)].flatMap((name, index) => (theme?.[name] ? [[index, theme[name]]] : [])),
  );
  const colorScheme = isDark ? "dark" : "light";
  return {
    colorScheme,
    variables: {
      "--cmux-surface-background": ground,
      "--cmux-surface-token": ground,
      "--cmux-surface-solid": ground,
      "--cmux-window-tint": "transparent",
      "--cmux-reading-background": ground,
      "--cmux-elevated-background": solid(6),
      "--cmux-popup-surface": solid(8),
      "--cmux-tooltip-tint": solid(10),
      "--cmux-tooltip-ink": ink,
      "--cmux-card-tint": solid(6),
      "--cmux-card-rim": clear(12),
      "--cmux-text": ink,
      "--cmux-text-secondary": solid(66),
      "--cmux-text-tertiary": solid(46),
      "--cmux-separator": clear(13),
      "--cmux-chrome-divider": clear(13),
      "--cmux-hover": clear(6),
      "--cmux-pressed": clear(10),
      "--cmux-selection": clear(14),
      "--cmux-text-selection": selection,
      "--cmux-caret": theme?.cursor ?? ink,
      "--cmux-accent": ink,
      "--cmux-on-accent": ground,
      "--cmux-lit-glyph": ink,
      "--cmux-scrim": "rgb(0 0 0 / 35%)",
    },
    terminal: {
      type: colorScheme,
      background: ground,
      foreground: ink,
      palette,
      selectionBackground: selection,
      fontFamily: null,
      fallbackFamilies: [],
    },
  };
}
