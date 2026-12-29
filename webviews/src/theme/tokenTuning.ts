// The math behind the per-token theme editor (cx-wqn5): the contrast floor each token keeps, the
// colors it snaps to (its own theme's and the nearest of every other theme's), and the lift that
// brings a color back over its floor. Pure, so the page and its tests share it.
import { deriveAppTheme, fit } from "./appTheme";
import { contrast, fromOklch, parseHex, toHex, toOklch, type OKLCH, type RGB } from "./color";
import type { GhosttyTheme } from "./ghosttyTheme";
import type { ThemeEditToken } from "./themeEdits";

/** What a token is read against, and the WCAG contrast it should keep there; null: no floor. */
export type ContrastFloor = { against: "background" | "foreground"; min: number } | null;

/**
 * Text on the background (foreground, and the background under it) keeps 4.5:1 (WCAG AA); the
 * cursor, the selection and the ANSI colors keep 3:1, the non-text and large-text floor most
 * themes already meet. ANSI 0 (black) is often the background itself, so it has none.
 */
export function contrastFloor(token: ThemeEditToken): ContrastFloor {
  switch (token) {
    case "foreground":
      return { against: "background", min: 4.5 };
    case "background":
      return { against: "foreground", min: 4.5 };
    case "selection":
      return { against: "foreground", min: 3 };
    case "0":
      return null;
    default:
      return { against: "background", min: 3 };
  }
}

/** A token's color in `theme`, as the terminal draws it. */
export function tokenColor(theme: GhosttyTheme, token: ThemeEditToken): string {
  switch (token) {
    case "background":
      return theme.background;
    case "foreground":
      return theme.foreground;
    case "cursor":
      return theme.cursorColor ?? theme.foreground;
    case "selection":
      return theme.selectionBackground ?? toHex(mixRgb(theme.background, theme.foreground, 0.25));
    case "accent":
      // Without its own accent, the one the app derives for the theme (neutral by default).
      return theme.accent ?? deriveAppTheme(theme).tokens.accent;
    default:
      return theme.palette[Number(token)] ?? theme.foreground;
  }
}

function mixRgb(a: string, b: string, fraction: number): RGB {
  const x = parseHex(a)!;
  const y = parseHex(b)!;
  return { r: x.r + (y.r - x.r) * fraction, g: x.g + (y.g - x.g) * fraction, b: x.b + (y.b - x.b) * fraction };
}

/** The contrast `color` reaches against what `token` is read on in `theme`; null with no floor. */
export function tokenContrast(theme: GhosttyTheme, token: ThemeEditToken, color: string): number | null {
  const floor = contrastFloor(token);
  const rgb = parseHex(color);
  const against = floor && parseHex(floor.against === "background" ? theme.background : theme.foreground);
  return floor && rgb && against ? contrast(rgb, against) : null;
}

/** `color` lifted (lightness only, hue kept) until it meets `token`'s floor in `theme`; unchanged when it does. */
export function meetFloor(theme: GhosttyTheme, token: ThemeEditToken, color: string): string {
  const floor = contrastFloor(token);
  const rgb = parseHex(color);
  const against = floor && parseHex(floor.against === "background" ? theme.background : theme.foreground);
  if (!floor || !rgb || !against) return color;
  return toHex(fit(rgb, [{ on: against, min: floor.min }]));
}

type Lab = readonly [number, number, number];
const DEG_TO_RAD = Math.PI / 180;

function hexToLab(value: string): Lab | null {
  const rgb = parseHex(value);
  if (!rgb) return null;
  const lch = toOklch(rgb);
  const rad = lch.h * DEG_TO_RAD;
  return [lch.l, lch.c * Math.cos(rad), lch.c * Math.sin(rad)];
}

function labDistance(a: Lab | null, b: Lab | null): number {
  if (!a || !b) return Infinity;
  return Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2]);
}

/** OKLab distance: about 0.02 is a just-noticeable difference. */
export function colorDistance(a: string, b: string): number {
  return labDistance(hexToLab(a), hexToLab(b));
}

function uniqueThemeColors(themes: Iterable<GhosttyTheme>, skipName?: string): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  const push = (value: string | null | undefined) => {
    if (!value) return;
    const lower = value.toLowerCase();
    if (!seen.has(lower)) {
      seen.add(lower);
      out.push(lower);
    }
  };
  for (const t of themes) {
    if (skipName !== undefined && t.name === skipName) continue;
    push(t.background);
    push(t.foreground);
    for (let i = 0; i < t.palette.length; i += 1) push(t.palette[i]);
  }
  return out;
}

/**
 * The colors a token snaps to, nearest first: the theme's own (its other tokens), then the nearest
 * of every other theme's colors, no two closer than a just-noticeable step. At most `limit`.
 */
export function snapColors(
  theme: GhosttyTheme,
  token: ThemeEditToken,
  color: string,
  others: Iterable<GhosttyTheme>,
  limit = 10,
): string[] {
  if (limit <= 0) return [];
  const targetLower = color.toLowerCase();
  const current = tokenColor(theme, token).toLowerCase();
  const targetLab = hexToLab(targetLower);
  const chosen: string[] = [];
  const chosenLabs: (Lab | null)[] = [];

  const rank = (candidates: string[]) => {
    const scored: { hex: string; lab: Lab | null; dist: number }[] = [];
    for (let i = 0; i < candidates.length; i += 1) {
      const hex = candidates[i]!;
      const lab = hexToLab(hex);
      scored.push({ hex, lab, dist: labDistance(lab, targetLab) });
    }
    scored.sort((a, b) => a.dist - b.dist);
    return scored;
  };

  const add = (candidate: { hex: string; lab: Lab | null }) => {
    if (candidate.hex === targetLower || candidate.hex === current) return;
    for (let i = 0; i < chosenLabs.length; i += 1) {
      if (labDistance(chosenLabs[i]!, candidate.lab) < 0.02) return;
    }
    chosen.push(candidate.hex);
    chosenLabs.push(candidate.lab);
  };

  const ownRanked = rank(uniqueThemeColors([theme]));
  const ownCap = Math.min(ownRanked.length, Math.ceil(limit / 2));
  for (let i = 0; i < ownCap && chosen.length < limit; i += 1) add(ownRanked[i]!);

  if (chosen.length < limit) {
    const poolRanked = rank(uniqueThemeColors(others, theme.name));
    for (let i = 0; i < poolRanked.length && chosen.length < limit; i += 1) add(poolRanked[i]!);
  }
  return chosen;
}

/**
 * A slider's color pulled onto a snap color within `radius` (OKLab), as a magnet does; else itself.
 * Only a snap the slider moves toward from `from` pulls, so a step away from a snap leaves it.
 */
export function magnet(color: string, snaps: readonly string[], from?: string, radius = 0.025): string {
  const colorLab = hexToLab(color);
  if (!colorLab) return color;
  const fromLab = from !== undefined ? hexToLab(from) : undefined;
  let best: string | null = null;
  let distance = radius;
  for (let i = 0; i < snaps.length; i += 1) {
    const snap = snaps[i]!;
    const snapLab = hexToLab(snap);
    const d = labDistance(colorLab, snapLab);
    if (from !== undefined && d >= labDistance(fromLab ?? null, snapLab)) continue;
    if (d < distance) {
      best = snap;
      distance = d;
    }
  }
  return best ?? color;
}

/** `#rrggbb` from OKLCH channels (chroma reduced to stay in sRGB). */
export function hexFromOklch(lch: OKLCH): string {
  return toHex(fromOklch(lch));
}

/** OKLCH channels of `#rrggbb`. */
export function oklchFromHex(hex: string): OKLCH {
  return toOklch(parseHex(hex) ?? { r: 0, g: 0, b: 0 });
}
