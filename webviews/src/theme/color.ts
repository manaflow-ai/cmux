// Color math for the app theme (appTheme.ts): sRGB hex in and out, WCAG 2 relative luminance and
// contrast, and OKLCH (Björn Ottosson's OKLab in polar form) to move a color's lightness while its
// hue stays the same. Pure functions with no DOM, so a Swift or Rust port can replay them.

/** An opaque sRGB color with channels in 0...1. */
export type RGB = { r: number; g: number; b: number };

/** OKLCH: lightness 0...1, chroma 0...~0.37, hue in degrees 0...360. */
export type OKLCH = { l: number; c: number; h: number };

const clamp01 = (value: number) => Math.min(Math.max(value, 0), 1);

const HEX_BYTES: readonly string[] = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));

function hexNibble(code: number): number {
  if (code >= 48 && code <= 57) return code - 48;
  if (code >= 97 && code <= 102) return code - 87;
  if (code >= 65 && code <= 70) return code - 55;
  return -1;
}

/** `#rgb`, `#rrggbb` or `#rrggbbaa` (alpha ignored; the `#` optional); null when malformed. */
export function parseHex(text: string): RGB | null {
  const trimmed = text.trim();
  const offset = trimmed.charCodeAt(0) === 35 ? 1 : 0;
  const len = trimmed.length - offset;
  if (len === 3) {
    const n0 = hexNibble(trimmed.charCodeAt(offset));
    const n1 = hexNibble(trimmed.charCodeAt(offset + 1));
    const n2 = hexNibble(trimmed.charCodeAt(offset + 2));
    if ((n0 | n1 | n2) < 0) return null;
    return {
      r: ((n0 << 4) | n0) / 255,
      g: ((n1 << 4) | n1) / 255,
      b: ((n2 << 4) | n2) / 255,
    };
  }
  if (len !== 6 && len !== 8) return null;
  const n0 = hexNibble(trimmed.charCodeAt(offset));
  const n1 = hexNibble(trimmed.charCodeAt(offset + 1));
  const n2 = hexNibble(trimmed.charCodeAt(offset + 2));
  const n3 = hexNibble(trimmed.charCodeAt(offset + 3));
  const n4 = hexNibble(trimmed.charCodeAt(offset + 4));
  const n5 = hexNibble(trimmed.charCodeAt(offset + 5));
  if ((n0 | n1 | n2 | n3 | n4 | n5) < 0) return null;
  return {
    r: ((n0 << 4) | n1) / 255,
    g: ((n2 << 4) | n3) / 255,
    b: ((n4 << 4) | n5) / 255,
  };
}

/** `#rrggbb`, each channel rounded to 8 bits. */
export function toHex(color: RGB): string {
  const r = Math.round(clamp01(color.r) * 255);
  const g = Math.round(clamp01(color.g) * 255);
  const b = Math.round(clamp01(color.b) * 255);
  return `#${HEX_BYTES[r] ?? r.toString(16).padStart(2, "0")}${HEX_BYTES[g] ?? g.toString(16).padStart(2, "0")}${HEX_BYTES[b] ?? b.toString(16).padStart(2, "0")}`;
}

/** The color as its 8-bit hex rounds it, so a contrast check sees what a screen shows. */
export const quantized = (color: RGB): RGB => ({
  r: Math.round(clamp01(color.r) * 255) / 255,
  g: Math.round(clamp01(color.g) * 255) / 255,
  b: Math.round(clamp01(color.b) * 255) / 255,
});

const toLinear = (c: number) => (c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4));
const fromLinear = (c: number) => (c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055);

const TO_LINEAR_8BIT = new Float64Array(256);
for (let i = 0; i < 256; i += 1) TO_LINEAR_8BIT[i] = toLinear(i / 255);

/** WCAG 2 relative luminance. */
export function luminance(color: RGB): number {
  return 0.2126 * toLinear(color.r) + 0.7152 * toLinear(color.g) + 0.0722 * toLinear(color.b);
}

/** WCAG 2 relative luminance for integer 8-bit sRGB channels (0...255), exact match to `luminance({ r: r/255, ... })`. */
export function luminance8Bit(r: number, g: number, b: number): number {
  return 0.2126 * TO_LINEAR_8BIT[r]! + 0.7152 * TO_LINEAR_8BIT[g]! + 0.0722 * TO_LINEAR_8BIT[b]!;
}

/** WCAG 2 contrast ratio from two precomputed luminances, 1...21. */
export function contrastFromLuminance(x: number, y: number): number {
  return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05);
}

/** WCAG 2 contrast ratio, 1...21. */
export function contrast(a: RGB, b: RGB): number {
  return contrastFromLuminance(luminance(a), luminance(b));
}

/** Linear-light mix in sRGB space: `fraction` 0 is `a`, 1 is `b`. */
export function mix(a: RGB, b: RGB, fraction: number): RGB {
  const t = clamp01(fraction);
  return { r: a.r + (b.r - a.r) * t, g: a.g + (b.g - a.g) * t, b: a.b + (b.b - a.b) * t };
}

export const WHITE: RGB = { r: 1, g: 1, b: 1 };
export const BLACK: RGB = { r: 0, g: 0, b: 0 };

export function toOklch(color: RGB): OKLCH {
  const r = toLinear(color.r);
  const g = toLinear(color.g);
  const b = toLinear(color.b);
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  const L = 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s;
  const A = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s;
  const B = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s;
  const hue = (Math.atan2(B, A) * 180) / Math.PI;
  return { l: L, c: Math.hypot(A, B), h: hue < 0 ? hue + 360 : hue };
}

/**
 * The sRGB color of an OKLCH value with precomputed `cos(h)` / `sin(h)` (radians). Out of gamut,
 * chroma drops (hue and lightness kept) until the color fits, matching `fromOklch`.
 */
function fromOklchTrig(lRaw: number, cRaw: number, cosH: number, sinH: number): RGB {
  const l = clamp01(lRaw);
  let high = Math.max(cRaw, 0);
  let a = high * cosH;
  let b = high * sinH;
  let lv = l + 0.3963377774 * a + 0.2158037573 * b;
  let mv = l - 0.1055613458 * a - 0.0638541728 * b;
  let sv = l - 0.0894841775 * a - 1.291485548 * b;
  let l_ = lv * lv * lv;
  let m_ = mv * mv * mv;
  let s_ = sv * sv * sv;
  let r = 4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_;
  let g = -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_;
  let bl = -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_;
  if (!(r >= -1e-4 && r <= 1 + 1e-4 && g >= -1e-4 && g <= 1 + 1e-4 && bl >= -1e-4 && bl <= 1 + 1e-4)) {
    let low = 0;
    let bestR = 0;
    let bestG = 0;
    let bestB = 0;
    let hasLow = false;
    for (let step = 0; step < 24; step += 1) {
      const middle = (low + high) / 2;
      a = middle * cosH;
      b = middle * sinH;
      lv = l + 0.3963377774 * a + 0.2158037573 * b;
      mv = l - 0.1055613458 * a - 0.0638541728 * b;
      sv = l - 0.0894841775 * a - 1.291485548 * b;
      l_ = lv * lv * lv;
      m_ = mv * mv * mv;
      s_ = sv * sv * sv;
      const mr = 4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_;
      const mg = -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_;
      const mb = -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_;
      if (mr >= -1e-4 && mr <= 1 + 1e-4 && mg >= -1e-4 && mg <= 1 + 1e-4 && mb >= -1e-4 && mb <= 1 + 1e-4) {
        low = middle;
        bestR = mr;
        bestG = mg;
        bestB = mb;
        hasLow = true;
      } else {
        high = middle;
      }
    }
    if (hasLow) {
      r = bestR;
      g = bestG;
      bl = bestB;
    } else {
      l_ = l * l * l;
      r = 4.0767416621 * l_ - 3.3077115913 * l_ + 0.2309699292 * l_;
      g = -1.2684380046 * l_ + 2.6097574011 * l_ - 0.3413193965 * l_;
      bl = -0.0041960863 * l_ - 0.7034186147 * l_ + 1.707614701 * l_;
    }
  }
  return {
    r: clamp01(fromLinear(clamp01(r))),
    g: clamp01(fromLinear(clamp01(g))),
    b: clamp01(fromLinear(clamp01(bl))),
  };
}

/**
 * The sRGB color of an OKLCH value. Out of gamut, chroma drops (hue and lightness kept) until the
 * color fits, the CSS Color 4 approach without its perceptual tolerance.
 */
/**
 * Zero-allocation 8-bit quantized variant of `fromOklchTrig` returning `(r8 << 16) | (g8 << 8) | b8`.
 */
export function fromOklchTrigPacked8Bit(lRaw: number, cRaw: number, cosH: number, sinH: number): number {
  const l = clamp01(lRaw);
  let high = Math.max(cRaw, 0);
  let a = high * cosH;
  let b = high * sinH;
  let lv = l + 0.3963377774 * a + 0.2158037573 * b;
  let mv = l - 0.1055613458 * a - 0.0638541728 * b;
  let sv = l - 0.0894841775 * a - 1.291485548 * b;
  let l_ = lv * lv * lv;
  let m_ = mv * mv * mv;
  let s_ = sv * sv * sv;
  let r = 4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_;
  let g = -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_;
  let bl = -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_;
  if (!(r >= -1e-4 && r <= 1 + 1e-4 && g >= -1e-4 && g <= 1 + 1e-4 && bl >= -1e-4 && bl <= 1 + 1e-4)) {
    let low = 0;
    let bestR = 0;
    let bestG = 0;
    let bestB = 0;
    let hasLow = false;
    for (let step = 0; step < 24; step += 1) {
      const middle = (low + high) / 2;
      a = middle * cosH;
      b = middle * sinH;
      lv = l + 0.3963377774 * a + 0.2158037573 * b;
      mv = l - 0.1055613458 * a - 0.0638541728 * b;
      sv = l - 0.0894841775 * a - 1.291485548 * b;
      l_ = lv * lv * lv;
      m_ = mv * mv * mv;
      s_ = sv * sv * sv;
      const mr = 4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_;
      const mg = -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_;
      const mb = -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_;
      if (mr >= -1e-4 && mr <= 1 + 1e-4 && mg >= -1e-4 && mg <= 1 + 1e-4 && mb >= -1e-4 && mb <= 1 + 1e-4) {
        low = middle;
        bestR = mr;
        bestG = mg;
        bestB = mb;
        hasLow = true;
      } else {
        high = middle;
      }
    }
    if (hasLow) {
      r = bestR;
      g = bestG;
      bl = bestB;
    } else {
      l_ = l * l * l;
      r = 4.0767416621 * l_ - 3.3077115913 * l_ + 0.2309699292 * l_;
      g = -1.2684380046 * l_ + 2.6097574011 * l_ - 0.3413193965 * l_;
      bl = -0.0041960863 * l_ - 0.7034186147 * l_ + 1.707614701 * l_;
    }
  }
  const r8 = Math.round(clamp01(fromLinear(clamp01(r))) * 255);
  const g8 = Math.round(clamp01(fromLinear(clamp01(g))) * 255);
  const b8 = Math.round(clamp01(fromLinear(clamp01(bl))) * 255);
  return (r8 << 16) | (g8 << 8) | b8;
}

export function fromOklch(color: OKLCH): RGB {
  const radians = (color.h * Math.PI) / 180;
  return fromOklchTrig(color.l, color.c, Math.cos(radians), Math.sin(radians));
}

/** The smallest angle between two hues, in degrees. */
export function hueDistance(a: number, b: number): number {
  const d = Math.abs(a - b) % 360;
  return d > 180 ? 360 - d : d;
}
