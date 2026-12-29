// Syntax colors for the diff viewer's Shiki theme, taken from the terminal's ANSI palette the
// host sends (`appearance.themes.{light,dark}.palette`, Ghostty `palette = N=#rrggbb`).

/// Ghostty's default palette (Apple System Colors), the same one the host falls back to. Used
/// for any slot the host leaves out, so a page without a palette still highlights.
export const defaultSyntaxPalettes: Record<"light" | "dark", Record<string, string>> = {
  light: {
    "0": "#1a1a1a",
    "1": "#cc372e",
    "2": "#26a439",
    "3": "#cdac08",
    "4": "#0869cb",
    "5": "#9647bf",
    "6": "#479ec2",
    "7": "#98989d",
    "8": "#464646",
    "9": "#ff453a",
    "10": "#32d74b",
    "11": "#e5bc00",
    "12": "#0a84ff",
    "13": "#bf5af2",
    "14": "#69c9f2",
    "15": "#ffffff",
  },
  dark: {
    "0": "#1a1a1a",
    "1": "#cc372e",
    "2": "#26a439",
    "3": "#cdac08",
    "4": "#0869cb",
    "5": "#9647bf",
    "6": "#479ec2",
    "7": "#98989d",
    "8": "#464646",
    "9": "#ff453a",
    "10": "#32d74b",
    "11": "#ffd60a",
    "12": "#0a84ff",
    "13": "#bf5af2",
    "14": "#76d6ff",
    "15": "#ffffff",
  },
};

/// Minimum contrast of a token against the background. Below WCAG's 4.5 for body text on
/// purpose: terminal palettes sit around 3 to 5, and raising every hue to 4.5 washes them out.
export const SYNTAX_MIN_CONTRAST = 3;

/// The color for the first palette slot that has one (host palette, then the default palette),
/// blended toward `foreground` just enough to reach `minimumContrast` against every one of
/// `backgrounds` (one opaque theme color, or a see-through window's tint over each desktop it may
/// show, appearance.ts `syntaxBackdrops`).
export function syntaxPaletteColor(
  palette: Record<string, string | undefined>,
  slots: readonly number[],
  type: "light" | "dark",
  backgrounds: string | readonly string[],
  foreground: string,
  minimumContrast = SYNTAX_MIN_CONTRAST,
): string {
  let color: string | undefined;
  for (let i = 0; i < slots.length; i += 1) {
    const candidate = palette[String(slots[i])];
    if (isColorString(candidate)) {
      color = candidate;
      break;
    }
  }
  if (color === undefined) {
    const fallback = defaultSyntaxPalettes[type];
    for (let i = 0; i < slots.length; i += 1) {
      const candidate = fallback[String(slots[i])];
      if (isColorString(candidate)) {
        color = candidate;
        break;
      }
    }
  }
  if (color === undefined) return foreground;
  const grounds = typeof backgrounds === "string" ? [backgrounds] : backgrounds;
  return withMinimumContrastOn(color, grounds, foreground, minimumContrast);
}

/// How much of the plain text's own contrast a code color must keep where the text itself reads
/// under `SYNTAX_MIN_CONTRAST` (a faint see-through tint over a light desktop): asking more would
/// turn every hue into the text color.
const SYNTAX_SHARE_OF_TEXT = 2 / 3;

/// `color` unchanged when it reaches the floor on every one of `backgrounds`; otherwise the least
/// blend toward `toward` that does. The floor is `minimumContrast`, or, on backgrounds where `toward`
/// (the text color) itself reads fainter, ``SYNTAX_SHARE_OF_TEXT`` of what the text gets there.
export function withMinimumContrastOn(
  color: string,
  backgrounds: readonly string[],
  toward: string,
  minimumContrast: number,
): string {
  const rgb = parseHex(color);
  const target = parseHex(toward);
  if (rgb == null || target == null) return color.trim();
  const groundLums: number[] = [];
  for (let i = 0; i < backgrounds.length; i += 1) {
    const ground = parseHex(backgrounds[i]!);
    if (ground != null) groundLums.push(luminance(ground));
  }
  if (groundLums.length === 0) return color.trim();
  const targetLum = luminance(target);
  const floors: number[] = [];
  for (let i = 0; i < groundLums.length; i += 1) {
    floors.push(Math.min(minimumContrast, contrastLum(targetLum, groundLums[i]!) * SYNTAX_SHARE_OF_TEXT));
  }
  const reads = (candidate: RGB) => {
    const lum = luminance(candidate);
    for (let i = 0; i < groundLums.length; i += 1) {
      if (contrastLum(lum, groundLums[i]!) < floors[i]!) return false;
    }
    return true;
  };
  if (reads(rgb)) return toHex(rgb);
  for (let step = 1; step <= 20; step++) {
    // Measured as the rounded channel values its hex becomes, so rounding never drops it below the floor.
    const mixed = mixRounded(rgb, target, step / 20);
    if (reads(mixed)) return toHex(mixed);
  }
  return toHex(target);
}

/// `color` unchanged when it reaches `minimumContrast` on `background`; otherwise the least
/// blend toward `toward` that does (the hue survives, unlike snapping to black or white).
export function withMinimumContrast(
  color: string,
  background: string,
  toward: string,
  minimumContrast: number,
): string {
  const rgb = parseHex(color);
  const bg = parseHex(background);
  const target = parseHex(toward);
  if (rgb == null || bg == null || target == null) return color.trim();
  const bgLum = luminance(bg);
  if (contrastLum(luminance(rgb), bgLum) >= minimumContrast) return toHex(rgb);
  for (let step = 1; step <= 20; step++) {
    // Measured as the rounded channel values its hex becomes, so rounding never drops it below the minimum.
    const mixed = mixRounded(rgb, target, step / 20);
    if (contrastLum(luminance(mixed), bgLum) >= minimumContrast) return toHex(mixed);
  }
  return toHex(target);
}

/// `color` moved `amount` (0 to 1) of the way to `toward`; `color` itself when either is not hex.
export function mixColors(color: string, toward: string, amount: number): string {
  const from = parseHex(color);
  const to = parseHex(toward);
  return from == null || to == null ? color.trim() : toHex(mix(from, to, amount));
}

export function contrastBetween(a: string, b: string): number | null {
  const left = parseHex(a);
  const right = parseHex(b);
  return left == null || right == null ? null : contrastLum(luminance(left), luminance(right));
}

type RGB = [number, number, number];

const HEX3_RE = /^[0-9a-f]{3}$/i;
const HEX6_OR_8_RE = /^[0-9a-f]{6}(?:[0-9a-f]{2})?$/i;

function isColorString(value: unknown): value is string {
  return typeof value === "string" && value.trim() !== "";
}

function parseHex(value: string): RGB | null {
  const trimmed = value.trim();
  const hex = trimmed.charCodeAt(0) === 35 ? trimmed.slice(1) : trimmed;
  if (hex.length === 3 && HEX3_RE.test(hex)) {
    return [Number.parseInt(hex[0]!, 16) * 17, Number.parseInt(hex[1]!, 16) * 17, Number.parseInt(hex[2]!, 16) * 17];
  }
  if ((hex.length === 6 || hex.length === 8) && HEX6_OR_8_RE.test(hex)) {
    return [
      Number.parseInt(hex.slice(0, 2), 16),
      Number.parseInt(hex.slice(2, 4), 16),
      Number.parseInt(hex.slice(4, 6), 16),
    ];
  }
  return null;
}

function byteHex(channel: number): string {
  return Math.round(channel).toString(16).padStart(2, "0");
}

function toHex([red, green, blue]: RGB): string {
  return `#${byteHex(red)}${byteHex(green)}${byteHex(blue)}`;
}

function mix(from: RGB, to: RGB, amount: number): RGB {
  return [
    from[0] + (to[0] - from[0]) * amount,
    from[1] + (to[1] - from[1]) * amount,
    from[2] + (to[2] - from[2]) * amount,
  ];
}

function mixRounded(from: RGB, to: RGB, amount: number): RGB {
  return [
    Math.round(from[0] + (to[0] - from[0]) * amount),
    Math.round(from[1] + (to[1] - from[1]) * amount),
    Math.round(from[2] + (to[2] - from[2]) * amount),
  ];
}

function contrastLum(a: number, b: number): number {
  return a >= b ? (a + 0.05) / (b + 0.05) : (b + 0.05) / (a + 0.05);
}

function linearChannel(value: number): number {
  const normalized = value / 255;
  return normalized <= 0.03928 ? normalized / 12.92 : ((normalized + 0.055) / 1.055) ** 2.4;
}

function luminance([red, green, blue]: RGB): number {
  return 0.2126 * linearChannel(red) + 0.7152 * linearChannel(green) + 0.0722 * linearChannel(blue);
}
