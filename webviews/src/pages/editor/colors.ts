// CSS colors to the `#rrggbbaa` hex Monaco's theme takes. A `--cmux-editor-*` value may be any CSS
// color (`light-dark()`, `color-mix()`, `var()`); the engine resolves it on a probe element inside the
// editor (so the scheme and the user's theme.css apply) and this module reads the computed color.

/** `rgb()`/`rgba()`/`color(srgb ...)` as computed by WebKit or Chromium, to hex; null otherwise. */
export function computedColorToHex(computed: string): string | null {
  const value = computed.trim();
  const channel = (text: string, scale: number) => {
    const number = Number.parseFloat(text);
    if (!Number.isFinite(number)) return null;
    return Math.max(0, Math.min(255, Math.round(text.trim().endsWith("%") ? (number / 100) * 255 : number * scale)));
  };
  const alpha = (text: string | undefined) => {
    if (text === undefined) return 255;
    const number = Number.parseFloat(text);
    if (!Number.isFinite(number)) return 255;
    return Math.max(0, Math.min(255, Math.round((text.trim().endsWith("%") ? number / 100 : number) * 255)));
  };
  let rgba: number[] | null = null;
  const rgb = value.match(/^rgba?\(\s*([^,\s/]+)[\s,]+([^,\s/]+)[\s,]+([^,\s/)]+)(?:\s*[,/]\s*([^)\s]+))?\s*\)$/i);
  if (rgb) {
    const parts = [channel(rgb[1], 1), channel(rgb[2], 1), channel(rgb[3], 1)];
    if (parts.every((part) => part !== null)) rgba = [...(parts as number[]), alpha(rgb[4])];
  }
  const srgb = value.match(/^color\(\s*srgb\s+([^\s/]+)\s+([^\s/]+)\s+([^\s/)]+)(?:\s*\/\s*([^)\s]+))?\s*\)$/i);
  if (srgb) {
    const parts = [channel(srgb[1], 255), channel(srgb[2], 255), channel(srgb[3], 255)];
    if (parts.every((part) => part !== null)) rgba = [...(parts as number[]), alpha(srgb[4])];
  }
  if (!rgba) return null;
  return `#${rgba.map((part) => part.toString(16).padStart(2, "0")).join("")}`;
}

/** Resolves a CSS color value inside `scope` and returns it as hex, or null when it is not a color. */
export function cssColorToHex(value: string, scope: HTMLElement): string | null {
  const text = value.trim();
  if (!text) return null;
  if (text === "transparent") return "#00000000";
  if (/^#[0-9a-f]{3,8}$/i.test(text)) return text;
  const probe = scope.ownerDocument.createElement("span");
  probe.style.display = "none";
  probe.style.color = text;
  if (!probe.style.color) return null;
  scope.append(probe);
  try {
    return computedColorToHex(getComputedStyle(probe).color);
  } finally {
    probe.remove();
  }
}

/** Parses `#rgb`, `#rgba`, `#rrggbb`, or `#rrggbbaa` into `[r, g, b, a]` bytes (0-255). */
export function parseHexRgba(hex: string): [number, number, number, number] | null {
  const match = hex.trim().match(/^#([0-9a-f]+)$/i);
  if (!match) return null;
  const digits = match[1];
  if (digits.length === 3 || digits.length === 4) {
    const r = Number.parseInt(digits[0] + digits[0], 16);
    const g = Number.parseInt(digits[1] + digits[1], 16);
    const b = Number.parseInt(digits[2] + digits[2], 16);
    const a = digits.length === 4 ? Number.parseInt(digits[3] + digits[3], 16) : 255;
    return [r, g, b, a];
  }
  if (digits.length === 6 || digits.length === 8) {
    const r = Number.parseInt(digits.slice(0, 2), 16);
    const g = Number.parseInt(digits.slice(2, 4), 16);
    const b = Number.parseInt(digits.slice(4, 6), 16);
    const a = digits.length === 8 ? Number.parseInt(digits.slice(6, 8), 16) : 255;
    return [r, g, b, a];
  }
  return null;
}

/** Alpha byte (0-255) of a hex color, or null when invalid. */
export function hexAlpha(hex: string): number | null {
  return parseHexRgba(hex)?.[3] ?? null;
}

function formatOpaqueHex(r: number, g: number, b: number): string {
  const clamp = (value: number) => Math.max(0, Math.min(255, Math.round(value)));
  return `#${[clamp(r), clamp(g), clamp(b), 255].map((part) => part.toString(16).padStart(2, "0")).join("")}`;
}

/**
 * Composites `foregroundHex` over `backgroundHex` treated as opaque, returning an opaque
 * `#rrggbbff` color (alpha = 255). Used for floating Monaco surfaces (sticky scroll, widgets)
 * that sit above scrolling code and must never let underlying lines bleed through.
 */
export function compositeOverOpaque(foregroundHex: string, backgroundHex: string): string | null {
  const bg = parseHexRgba(backgroundHex);
  if (!bg) return null;
  const fg = parseHexRgba(foregroundHex);
  if (!fg) return formatOpaqueHex(bg[0], bg[1], bg[2]);
  const [fr, fgCh, fb, fa] = fg;
  if (fa >= 255) return formatOpaqueHex(fr, fgCh, fb);
  if (fa <= 0) return formatOpaqueHex(bg[0], bg[1], bg[2]);
  const inv = 255 - fa;
  return formatOpaqueHex((fr * fa + bg[0] * inv) / 255, (fgCh * fa + bg[1] * inv) / 255, (fb * fa + bg[2] * inv) / 255);
}

/**
 * Returns an opaque `#rrggbbff` hex color (alpha = 255): `colorHex` composited over `fallbackHex`,
 * or `fallbackHex` made opaque when `colorHex` is missing or unparseable.
 */
/** Last-resort opaque fallbacks when CSS surface tokens are unavailable (e.g. detached tests). */
export const DEFAULT_OPAQUE_DARK_HEX = "#1e1e1eff"; // colour-allow: Monaco defineTheme fallback requires literal #RRGGBBAA hex
export const DEFAULT_OPAQUE_LIGHT_HEX = "#ffffffff"; // colour-allow: Monaco defineTheme fallback requires literal #RRGGBBAA hex

export function ensureOpaqueHex(colorHex: string | null | undefined, fallbackHex: string): string {
  const parsedFallback = parseHexRgba(fallbackHex);
  const base = parsedFallback
    ? formatOpaqueHex(parsedFallback[0], parsedFallback[1], parsedFallback[2])
    : DEFAULT_OPAQUE_DARK_HEX;
  if (!colorHex) return base;
  return compositeOverOpaque(colorHex, base) ?? base;
}
