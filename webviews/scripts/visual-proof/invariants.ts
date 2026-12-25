import { createRequire } from "node:module";
import pixelmatch from "pixelmatch";

type PngInstance = {
  width: number;
  height: number;
  data: Buffer;
};

type PngConstructor = {
  new (options?: { width?: number; height?: number }): PngInstance;
  sync: {
    read(buffer: Buffer): PngInstance;
    write(png: PngInstance): Buffer;
  };
};

const { PNG } = createRequire(import.meta.url)("pngjs") as { PNG: PngConstructor };
import type {
  ClippedTextSample,
  ContrastSample,
  OverlapRectSample,
  PixelDiffSummary,
  RectBox,
  VisualProofViolation,
} from "./types";

export type RgbaColor = {
  r: number;
  g: number;
  b: number;
  a: number;
};

/** Parses CSS `rgb(...)`, `rgba(...)`, or `#hex` strings into 0-255 RGB + 0-1 alpha. */
export function parseRgbaColor(input: string): RgbaColor | null {
  const trimmed = input.trim().toLowerCase();
  if (!trimmed || trimmed === "transparent") {
    return { r: 0, g: 0, b: 0, a: 0 };
  }

  const rgbMatch = /^rgba?\(\s*([0-9.]+)\s*[,\s]\s*([0-9.]+)\s*[,\s]\s*([0-9.]+)(?:\s*[,/]\s*([0-9.]+%?))?\s*\)$/.exec(
    trimmed,
  );
  if (rgbMatch) {
    const r = Math.min(255, Math.max(0, Number(rgbMatch[1])));
    const g = Math.min(255, Math.max(0, Number(rgbMatch[2])));
    const b = Math.min(255, Math.max(0, Number(rgbMatch[3])));
    let a = 1;
    if (rgbMatch[4] !== undefined) {
      a = rgbMatch[4].endsWith("%") ? Number(rgbMatch[4].slice(0, -1)) / 100 : Number(rgbMatch[4]);
    }
    if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b) || !Number.isFinite(a)) {
      return null;
    }
    return { r, g, b, a: Math.min(1, Math.max(0, a)) };
  }

  const hexMatch = /^#([0-9a-f]{3}|[0-9a-f]{4}|[0-9a-f]{6}|[0-9a-f]{8})$/.exec(trimmed);
  if (hexMatch) {
    const hex = hexMatch[1]!;
    if (hex.length === 3 || hex.length === 4) {
      const r = Number.parseInt(hex[0]! + hex[0]!, 16);
      const g = Number.parseInt(hex[1]! + hex[1]!, 16);
      const b = Number.parseInt(hex[2]! + hex[2]!, 16);
      const a = hex.length === 4 ? Number.parseInt(hex[3]! + hex[3]!, 16) / 255 : 1;
      return { r, g, b, a };
    }
    const r = Number.parseInt(hex.slice(0, 2), 16);
    const g = Number.parseInt(hex.slice(2, 4), 16);
    const b = Number.parseInt(hex.slice(4, 6), 16);
    const a = hex.length === 8 ? Number.parseInt(hex.slice(6, 8), 16) / 255 : 1;
    return { r, g, b, a };
  }

  return null;
}

/** Alpha-composites foreground `fg` over opaque background `bg`. */
export function compositeOver(fg: RgbaColor, bg: RgbaColor): RgbaColor {
  const a = fg.a;
  return {
    r: fg.r * a + bg.r * (1 - a),
    g: fg.g * a + bg.g * (1 - a),
    b: fg.b * a + bg.b * (1 - a),
    a: 1,
  };
}

function srgbToLinear(channel255: number): number {
  const s = channel255 / 255;
  return s <= 0.04045 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
}

/** WCAG 2.1 relative luminance for an RGB color (0..1). */
export function relativeLuminance(color: Pick<RgbaColor, "r" | "g" | "b">): number {
  const r = srgbToLinear(color.r);
  const g = srgbToLinear(color.g);
  const b = srgbToLinear(color.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

/** WCAG 2.1 contrast ratio between foreground and background (1..21). */
export function contrastRatio(fg: RgbaColor, bg: RgbaColor): number {
  const opaqueBg = bg.a < 1 ? compositeOver(bg, { r: 255, g: 255, b: 255, a: 1 }) : bg;
  const effectiveFg = fg.a < 1 ? compositeOver(fg, opaqueBg) : fg;
  const l1 = relativeLuminance(effectiveFg);
  const l2 = relativeLuminance(opaqueBg);
  const lighter = Math.max(l1, l2);
  const darker = Math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

export function evaluateHorizontalOverflow(
  documentScrollWidth: number,
  viewportWidth: number,
  overflowingElements: ReadonlyArray<{ selector: string; right: number; width: number }> = [],
  tolerancePx = 1,
): VisualProofViolation[] {
  const violations: VisualProofViolation[] = [];
  const docOverflowPx = Math.round((documentScrollWidth - viewportWidth) * 100) / 100;
  if (docOverflowPx > tolerancePx) {
    violations.push({
      kind: "horizontal-overflow",
      selector: "document.documentElement",
      message: `Document horizontal overflow of ${docOverflowPx}px (scrollWidth=${documentScrollWidth}px > viewportWidth=${viewportWidth}px).`,
      details: { documentScrollWidth, viewportWidth, overflowPx: docOverflowPx },
    });
  }
  for (const el of overflowingElements) {
    const excess = Math.round((el.right - viewportWidth) * 100) / 100;
    if (excess > tolerancePx) {
      violations.push({
        kind: "horizontal-overflow",
        selector: el.selector,
        message: `Element "${el.selector}" overflows viewport right edge by ${excess}px (right=${Math.round(el.right)}px > ${viewportWidth}px).`,
        details: { right: el.right, width: el.width, viewportWidth, overflowPx: excess },
      });
    }
  }
  return violations;
}

export function evaluateClippedText(samples: readonly ClippedTextSample[], tolerancePx = 2): VisualProofViolation[] {
  const violations: VisualProofViolation[] = [];
  for (const sample of samples) {
    if (sample.allowClip) continue;
    const clipsX =
      (sample.overflowX === "hidden" || sample.overflowX === "clip") &&
      sample.textOverflow !== "ellipsis" &&
      sample.scrollWidth - sample.clientWidth > tolerancePx;
    const clipsY =
      (sample.overflowY === "hidden" || sample.overflowY === "clip") &&
      sample.scrollHeight - sample.clientHeight > tolerancePx;
    if (!clipsX && !clipsY) continue;

    const axes: string[] = [];
    if (clipsX) axes.push(`width ${sample.scrollWidth}px > ${sample.clientWidth}px`);
    if (clipsY) axes.push(`height ${sample.scrollHeight}px > ${sample.clientHeight}px`);
    violations.push({
      kind: "clipped-text",
      selector: sample.selector,
      message: `Text in "${sample.selector}" is clipped (${axes.join(", ")}): "${sample.text.slice(0, 60)}".`,
      details: {
        scrollWidth: sample.scrollWidth,
        clientWidth: sample.clientWidth,
        scrollHeight: sample.scrollHeight,
        clientHeight: sample.clientHeight,
        overflowX: sample.overflowX,
        overflowY: sample.overflowY,
      },
    });
  }
  return violations;
}

export function rectIntersectionArea(a: RectBox, b: RectBox): number {
  const xOverlap = Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x);
  const yOverlap = Math.min(a.y + a.height, b.y + b.height) - Math.max(a.y, b.y);
  if (xOverlap <= 0 || yOverlap <= 0) return 0;
  return xOverlap * yOverlap;
}

/** Detects non-trivial pairwise bounding-box overlap among target elements. */
export function evaluateElementOverlaps(
  samples: readonly OverlapRectSample[],
  minOverlapPx = 1,
): VisualProofViolation[] {
  const violations: VisualProofViolation[] = [];
  for (let i = 0; i < samples.length; i += 1) {
    const a = samples[i]!;
    if (a.rect.width <= 0 || a.rect.height <= 0) continue;
    for (let j = i + 1; j < samples.length; j += 1) {
      const b = samples[j]!;
      if (b.rect.width <= 0 || b.rect.height <= 0) continue;
      const xOverlap = Math.min(a.rect.x + a.rect.width, b.rect.x + b.rect.width) - Math.max(a.rect.x, b.rect.x);
      const yOverlap = Math.min(a.rect.y + a.rect.height, b.rect.y + b.rect.height) - Math.max(a.rect.y, b.rect.y);
      if (xOverlap > minOverlapPx && yOverlap > minOverlapPx) {
        violations.push({
          kind: "element-overlap",
          selector: `${a.selector} <> ${b.selector}`,
          message: `Elements "${a.label}" and "${b.label}" overlap by ${Math.round(xOverlap)}x${Math.round(yOverlap)}px.`,
          details: {
            first: a,
            second: b,
            overlapWidth: Math.round(xOverlap * 100) / 100,
            overlapHeight: Math.round(yOverlap * 100) / 100,
          },
        });
      }
    }
  }
  return violations;
}

/** Evaluates WCAG contrast ratios for visible text samples (AA: 4.5 normal, 3.0 large >=18pt or bold >=14pt). */
export function evaluateContrastSamples(
  samples: readonly ContrastSample[],
  minNormalRatio = 4.5,
  minLargeRatio = 3.0,
): VisualProofViolation[] {
  const violations: VisualProofViolation[] = [];
  for (const sample of samples) {
    const fg = parseRgbaColor(sample.color);
    const bg = parseRgbaColor(sample.backgroundColor);
    if (!fg || !bg || fg.a === 0) continue;
    const isLarge = sample.fontSizePx >= 24 || (sample.fontSizePx >= 18.66 && sample.fontWeight >= 700);
    const threshold = isLarge ? Math.min(minNormalRatio, minLargeRatio) : minNormalRatio;
    const ratio = contrastRatio(fg, bg);
    if (ratio < threshold) {
      const rounded = Math.round(ratio * 100) / 100;
      violations.push({
        kind: "contrast-fail",
        selector: sample.selector,
        message: `Low contrast ${rounded}:1 (< ${threshold}:1) on "${sample.selector}" (${sample.color} on ${sample.backgroundColor}): "${sample.text.slice(0, 50)}".`,
        details: {
          ratio: rounded,
          threshold,
          color: sample.color,
          backgroundColor: sample.backgroundColor,
          fontSizePx: sample.fontSizePx,
          fontWeight: sample.fontWeight,
        },
      });
    }
  }
  return violations;
}

/** Evaluates exact computed CSS custom-property parity against expected values. */
export function evaluateCssVarParity(
  actual: Readonly<Record<string, string>>,
  expected: Readonly<Record<string, string>>,
): VisualProofViolation[] {
  const violations: VisualProofViolation[] = [];
  for (const [name, expectedValue] of Object.entries(expected)) {
    const normalizedExpected = expectedValue.trim();
    const normalizedActual = (actual[name] ?? "").trim();
    if (normalizedActual !== normalizedExpected) {
      violations.push({
        kind: "css-var-mismatch",
        selector: `:root(${name})`,
        message: `CSS custom property ${name} was "${normalizedActual}", expected "${normalizedExpected}".`,
        details: {
          variable: name,
          actual: normalizedActual,
          expected: normalizedExpected,
        },
      });
    }
  }
  return violations;
}

export type FrameDeltaStats = {
  frameCount: number;
  frameDeltaP50Ms: number;
  frameDeltaP95Ms: number;
  frameDeltaMaxMs: number;
  framesOver8_33ms: number;
  framesOver16_67ms: number;
};

function percentile(sorted: readonly number[], p: number): number {
  if (sorted.length === 0) return 0;
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil(sorted.length * p) - 1));
  return Math.round(sorted[idx]! * 100) / 100;
}

/** Summarizes requestAnimationFrame frame deltas against 120Hz (8.33ms) and 60Hz (16.67ms) budgets. */
export function summarizeFrameDeltas(deltasMs: readonly number[]): FrameDeltaStats {
  if (deltasMs.length === 0) {
    return {
      frameCount: 0,
      frameDeltaP50Ms: 0,
      frameDeltaP95Ms: 0,
      frameDeltaMaxMs: 0,
      framesOver8_33ms: 0,
      framesOver16_67ms: 0,
    };
  }
  const sorted = [...deltasMs].sort((a, b) => a - b);
  let over8 = 0;
  let over16 = 0;
  for (const d of sorted) {
    if (d > 8.33) over8 += 1;
    if (d > 16.67) over16 += 1;
  }
  return {
    frameCount: sorted.length,
    frameDeltaP50Ms: percentile(sorted, 0.5),
    frameDeltaP95Ms: percentile(sorted, 0.95),
    frameDeltaMaxMs: Math.round(sorted[sorted.length - 1]! * 100) / 100,
    framesOver8_33ms: over8,
    framesOver16_67ms: over16,
  };
}

/** Computes pixel-diff metrics + tight bounding box of changed pixels between two PNG buffers. */
export function diffPngBuffers(
  beforeBuf: Buffer,
  afterBuf: Buffer,
  options: {
    beforePath?: string;
    diffOutPath?: string;
    threshold?: number;
    includeDiffPng?: boolean;
  } = {},
): { summary: PixelDiffSummary; diffPngBuffer?: Buffer } {
  const before = PNG.sync.read(beforeBuf);
  const after = PNG.sync.read(afterBuf);
  const beforeDimensions = { width: before.width, height: before.height };
  const afterDimensions = { width: after.width, height: after.height };

  if (before.width !== after.width || before.height !== after.height) {
    const width = Math.max(before.width, after.width);
    const height = Math.max(before.height, after.height);
    const totalPixels = width * height;
    return {
      summary: {
        beforePath: options.beforePath ?? "",
        diffOutPath: options.diffOutPath,
        width,
        height,
        dimensionMismatch: true,
        beforeDimensions,
        afterDimensions,
        totalPixels,
        changedPixels: totalPixels,
        changedPercent: 100,
        diffBounds: { x: 0, y: 0, width, height },
      },
    };
  }

  const { width, height } = after;
  const diffPng = new PNG({ width, height });
  const threshold = options.threshold ?? 0.1;
  const changedPixels = pixelmatch(before.data, after.data, diffPng.data, width, height, {
    threshold,
    alpha: 0.1,
    diffColor: [255, 0, 85],
    diffColorAlt: [0, 180, 255],
    diffMask: true,
  });

  let minX = width;
  let minY = height;
  let maxX = -1;
  let maxY = -1;

  if (changedPixels > 0) {
    for (let y = 0; y < height; y += 1) {
      for (let x = 0; x < width; x += 1) {
        const idx = (y * width + x) * 4;
        // diffMask: true writes alpha=255 only for changed pixels and 0 for unchanged pixels.
        if (diffPng.data[idx + 3]! > 0) {
          if (x < minX) minX = x;
          if (y < minY) minY = y;
          if (x > maxX) maxX = x;
          if (y > maxY) maxY = y;
        }
      }
    }
  }

  const totalPixels = width * height;
  const changedPercent = totalPixels > 0 ? Math.round((changedPixels / totalPixels) * 10_000) / 100 : 0;
  const diffBounds: RectBox | null =
    maxX >= minX && maxY >= minY ? { x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1 } : null;

  let diffPngBuffer: Buffer | undefined;
  if (options.includeDiffPng || options.diffOutPath) {
    // Re-render readable side-overlay diff (non-mask) when outputting PNG for visual inspection.
    const visualDiff = new PNG({ width, height });
    pixelmatch(before.data, after.data, visualDiff.data, width, height, {
      threshold,
      alpha: 0.25,
      diffColor: [255, 0, 85],
    });
    diffPngBuffer = PNG.sync.write(visualDiff);
  }

  return {
    summary: {
      beforePath: options.beforePath ?? "",
      diffOutPath: options.diffOutPath,
      width,
      height,
      dimensionMismatch: false,
      beforeDimensions,
      afterDimensions,
      totalPixels,
      changedPixels,
      changedPercent,
      diffBounds,
    },
    diffPngBuffer,
  };
}
