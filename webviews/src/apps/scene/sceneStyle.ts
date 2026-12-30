import type { CSSProperties } from "react";
import sceneType from "../../../../schemas/type-scale/scene-type.json";
import type { SceneProps } from "./store";

const clamp = (value: number, low: number, high: number) => Math.min(Math.max(value, low), high);

export const sceneText = (value: unknown): string =>
  typeof value === "string" || typeof value === "number" ? String(value) : "";
export const sceneNumber = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) ? value : undefined;
const asRecord = (value: unknown): Record<string, unknown> | undefined =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
const EMPTY_RECORD: Record<string, unknown> = {};
export const sceneRecord = (value: unknown): Record<string, unknown> => asRecord(value) ?? EMPTY_RECORD;

const COLORS: Record<string, string> = {
  primary: "var(--agent-text)",
  // The theme's accent: its text color by default (the no-blue rule), its own hue with appearance.accent.
  accent: "var(--cmux-accent, var(--agent-text))",
  secondary: "var(--agent-muted)",
  // The theme's tertiary ink (WebTheme --cmux-text-tertiary, 3:1 on every fill). The fixed 38% wash read a widget's
  // icons at 2.71:1 on Catppuccin Mocha's card (control-contrast-2, apps.widgets).
  tertiary: "var(--cmux-text-tertiary, color-mix(in srgb, var(--agent-text) 38%, transparent))",
  separator: "var(--agent-border)",
  success: "var(--agent-status-success)",
  warning: "var(--agent-status-warning)",
  danger: "var(--agent-danger)",
  hover: "var(--agent-control-hover)",
  selected: "var(--agent-accent-soft)",
  badge: "var(--agent-control)",
  clear: "transparent",
};

/** The glass levels a node's `glass` prop names, as the native renderer's (CmuxNextDesign GlassLevel). */
export const SCENE_GLASS_LEVELS = ["chrome", "popover", "menu", "chip"] as const;
export type SceneGlassLevel = (typeof SCENE_GLASS_LEVELS)[number];

const HEX_COLOR_RE = /^#[\da-f]{6}([\da-f]{2})?$/i;
const FRAME_KEYS = ["width", "height", "minWidth", "maxWidth", "minHeight", "maxHeight"] as const;

/** A node's `glass` level, or undefined for none or an unknown one (which draws no glass). */
export function sceneGlass(value: unknown): SceneGlassLevel | undefined {
  if (value === "chrome" || value === "popover" || value === "menu" || value === "chip") return value;
  return undefined;
}

/** App colors are semantic tokens or hex, never arbitrary CSS. */
export function sceneColor(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  if (Object.hasOwn(COLORS, value)) return COLORS[value];
  return HEX_COLOR_RE.test(value) ? value : undefined;
}

/** A gradient fill (`background`, a shape's `fill`) as a CSS image: `{linear: {colors, angle?}}` or
 * `{radial: {colors}}`, 2 to 8 stops that are each a token or `#RRGGBB[AA]`, spaced evenly. `angle` is
 * in degrees the CSS way (0 up, 90 right, 180 down, the default). Anything else is undefined, so a
 * bad value draws no gradient rather than arbitrary CSS. */
export function sceneGradient(value: unknown): string | undefined {
  const record = asRecord(value);
  if (!record) return undefined;
  let kind: string | undefined;
  for (const key in record) {
    if (!Object.hasOwn(record, key)) continue;
    if (kind !== undefined) return undefined;
    kind = key;
  }
  if (kind !== "linear" && kind !== "radial") return undefined;
  const spec = asRecord(record[kind]);
  if (!spec) return undefined;
  for (const key in spec) {
    if (!Object.hasOwn(spec, key)) continue;
    if (key !== "colors" && !(kind === "linear" && key === "angle")) return undefined;
  }
  const stops: unknown = spec.colors;
  if (!Array.isArray(stops) || stops.length < 2 || stops.length > 8) return undefined;
  let colorList = "";
  for (let i = 0; i < stops.length; i += 1) {
    const color = sceneColor(stops[i]);
    if (color === undefined) return undefined;
    colorList = i === 0 ? color : `${colorList}, ${color}`;
  }
  if (kind === "radial") return `radial-gradient(closest-side, ${colorList})`;
  const angle = spec.angle === undefined ? 180 : sceneNumber(spec.angle);
  if (angle === undefined) return undefined;
  return `linear-gradient(${((angle % 360) + 360) % 360}deg, ${colorList})`;
}

export type SceneStyle = CSSProperties & { "--app-hover"?: string; "--app-x"?: string; "--app-y"?: string };

/** A ZStack child's `position`: its center at `{x, y}` points, or with `unit: "fraction"` at 0...1 of
 * the stack (SwiftUI's `.position`); an axis left out centers. Undefined without one. */
export function scenePosition(props: SceneProps): { x: string; y: string } | undefined {
  const position = asRecord(props.position);
  if (!position) return undefined;
  const x = sceneNumber(position.x);
  const y = sceneNumber(position.y);
  if (x === undefined && y === undefined) return undefined;
  const fraction = position.unit === "fraction";
  return {
    x: x === undefined ? "50%" : fraction ? `${x * 100}%` : `${x}px`,
    y: y === undefined ? "50%" : fraction ? `${y * 100}%` : `${y}px`,
  };
}
/** The scene's type, one table for both renderers (RFD 0009): every name a node's `font` may take, a
 * cmux type role (`numeral` ... `footnote`) or an Apple text style name, at one size and weight. AppKit
 * draws the same table (`SceneType`, which scripts/cmux-next/gen-type-scale.py writes from this file). */
type SceneTypeStyle = { name: string; size: number; weight: "regular" | "medium" | "semibold" | "bold" };
const SCENE_TYPE = new Map<string, SceneTypeStyle>();
for (const style of sceneType.roles as SceneTypeStyle[]) SCENE_TYPE.set(style.name, style);
for (const style of sceneType.styles as SceneTypeStyle[]) SCENE_TYPE.set(style.name, style);
const DEFAULT_SCENE_TYPE = SCENE_TYPE.get("body")!;

/** A `font` name's size and weight; an unknown name draws as `body`, as it does in AppKit. */
export function sceneTypeStyle(name: string): SceneTypeStyle {
  return SCENE_TYPE.get(name) ?? DEFAULT_SCENE_TYPE;
}

const WEIGHTS: Record<string, number> = {
  ultraLight: 200,
  thin: 200,
  light: 300,
  regular: 400,
  medium: 500,
  semibold: 600,
  bold: 700,
  heavy: 800,
  black: 900,
};

export function sceneStyle(props: SceneProps): SceneStyle {
  const style: SceneStyle = {};
  const padding = sceneNumber(props.padding);
  if (padding !== undefined) style.padding = padding;
  else {
    const edges = asRecord(props.padding);
    if (edges) {
      const top = sceneNumber(edges.top);
      const leading = sceneNumber(edges.leading);
      const bottom = sceneNumber(edges.bottom);
      const trailing = sceneNumber(edges.trailing);
      if (top !== undefined) style.paddingTop = top;
      if (leading !== undefined) style.paddingInlineStart = leading;
      if (bottom !== undefined) style.paddingBottom = bottom;
      if (trailing !== undefined) style.paddingInlineEnd = trailing;
    }
  }
  const horizontal = sceneNumber(props.paddingHorizontal);
  const vertical = sceneNumber(props.paddingVertical);
  if (horizontal !== undefined) style.paddingInline = horizontal;
  if (vertical !== undefined) style.paddingBlock = vertical;
  const frame = asRecord(props.frame);
  if (frame) {
    for (let i = 0; i < FRAME_KEYS.length; i += 1) {
      const key = FRAME_KEYS[i]!;
      const value = sceneNumber(frame[key]);
      if (value !== undefined) style[key] = Math.max(0, value);
      else if (frame[key] === "infinity") style[key] = key.startsWith("max") ? "none" : "100%";
    }
  }
  const opacity = sceneNumber(props.opacity);
  if (opacity !== undefined) style.opacity = Math.max(0, Math.min(1, opacity));
  // The node's own transform as the individual properties, so a value animation (`rotate` 350 to
  // 370 degrees turns 20, not back 340) and a loop or transition (`transform`) compose.
  // `offset` moves the drawing, then `rotation` turns it clockwise about the node's own center, so a
  // clock hand offset by half its length turns about the face's center. Neither moves the layout.
  const rotation = sceneNumber(props.rotation);
  const scale = sceneNumber(props.scale);
  if (scale !== undefined) style.scale = String(Math.max(0, scale));
  const position = scenePosition(props);
  const offset = offsetTranslate(props.offset);
  if (offset !== undefined && (rotation !== undefined || position !== undefined)) {
    // A rotated offset (a clock hand) or a positioned child (whose `translate` centers it on its
    // point) carries both in `transform`, offset first, so the rotation turns the offset too.
    const translatePart = `translate(${offset.replace(" ", ", ")})`;
    style.transform = rotation !== undefined ? `rotate(${rotation}deg) ${translatePart}` : translatePart;
  } else {
    if (rotation !== undefined) style.rotate = `${rotation}deg`;
    if (offset !== undefined) style.translate = offset;
  }
  const blur = sceneNumber(props.blur);
  const glow = glowFilter(props.glow);
  // An animated node keeps both functions so a blur or glow change interpolates (same filter list).
  if (props.animation !== undefined && (blur !== undefined || props.glow !== undefined)) {
    style.filter = `blur(${Math.max(0, blur ?? 0)}px) ${glow ?? "drop-shadow(0 0 0px transparent)"}`;
  } else if (blur !== undefined || glow) {
    const blurPart = blur !== undefined ? `blur(${Math.max(0, blur)}px)` : "";
    style.filter = blurPart && glow ? `${blurPart} ${glow}` : blurPart || glow || "";
  }
  // A `gradient` (the motion modifier) draws over a color `background`; a gradient `background` replaces the color.
  // Glass replaces the fill, a gradient one too, as it does in the native renderer.
  const glass = sceneGlass(props.glass) !== undefined;
  const backgroundGradient = glass ? undefined : sceneGradient(props.background);
  const backgroundImage = gradientImage(props.gradient) ?? backgroundGradient;
  if (backgroundImage !== undefined) style.backgroundImage = backgroundImage;
  const backgroundColor = glass || backgroundGradient ? undefined : sceneColor(props.background);
  if (backgroundColor !== undefined) style.backgroundColor = backgroundColor;
  const color = sceneColor(props.color);
  if (color !== undefined) style.color = color;
  const cornerRadius = sceneNumber(props.cornerRadius);
  if (cornerRadius !== undefined) style.borderRadius = cornerRadius;
  // `.clipped()`: the node's content (a child's slide or glow) stays inside its frame and corners.
  if (props.clipped === true) style.overflow = "hidden";
  const borderColor = sceneColor(props.borderColor);
  if (borderColor) {
    style.borderColor = borderColor;
    style.borderStyle = "solid";
    style.borderWidth = Math.max(0, sceneNumber(props.borderWidth) ?? 1);
  }
  const hoverBackground = sceneColor(props.hoverBackground);
  if (hoverBackground !== undefined) style["--app-hover"] = hoverBackground;
  if (position) {
    style["--app-x"] = position.x;
    style["--app-y"] = position.y;
  }
  const gap = sceneNumber(props.spacing);
  if (gap !== undefined) style.gap = gap;
  if (props.fixedSize === "both" || props.fixedSize === "horizontal") style.flexShrink = 0;
  // App controls follow the host's default cursor even when a cross-platform scene requests a hand.
  if (props.cursor === "pointer" || props.cursor === "default") style.cursor = "default";
  return style;
}

/** `fontDesign`: the system font's rounded, serif or monospaced design (scene.css's stacks: SF Pro
 * Rounded, New York, SF Mono where the system has them). The type scale still sets the size. */
const DESIGNS: Record<string, string> = {
  rounded: "var(--cmux-app-scene-font-rounded)",
  serif: "var(--cmux-app-scene-font-serif)",
  monospaced: "var(--cmux-app-scene-font-monospaced)",
};

export function textStyle(props: SceneProps): CSSProperties {
  const size = sceneNumber(props.font);
  const lines = sceneNumber(props.lineLimit);
  // A name draws its table size, grown with Interface Size like the chrome's `--text-*` steps.
  const named = typeof props.font === "string" ? sceneTypeStyle(props.font) : undefined;
  const weightKey = typeof props.weight === "string" ? props.weight : "";
  const designKey = typeof props.fontDesign === "string" ? props.fontDesign : "";
  const style: CSSProperties = {
    fontSize:
      size !== undefined
        ? Math.min(64, Math.max(6, size))
        : named && `calc(${named.size}px * var(--cmux-interface-scale, 1))`,
    fontWeight:
      (weightKey && Object.hasOwn(WEIGHTS, weightKey) ? WEIGHTS[weightKey] : undefined) ??
      (named && WEIGHTS[named.weight]),
    fontStyle: props.italic === true ? "italic" : undefined,
    textDecorationLine: props.strikethrough === true ? "line-through" : undefined,
    fontFamily:
      (designKey && Object.hasOwn(DESIGNS, designKey) ? DESIGNS[designKey] : undefined) ??
      (props.monospaced === true ? "var(--font-mono)" : undefined),
  };
  if (lines !== undefined) {
    if (lines > 1) {
      style.display = "-webkit-box";
      style.WebkitLineClamp = Math.max(1, Math.floor(lines));
      style.WebkitBoxOrient = "vertical";
      style.overflow = "hidden";
    } else {
      style.overflow = "hidden";
      style.textOverflow = "ellipsis";
      style.whiteSpace = "nowrap";
    }
  }
  return style;
}

/** `glow` as a CSS `drop-shadow()`, which follows the node's own shape (text, a circle, a capsule). */
export function glowFilter(value: unknown): string | undefined {
  const glow = asRecord(value);
  if (!glow) return undefined;
  const color = sceneColor(glow.color);
  const radius = sceneNumber(glow.radius);
  if (!color || radius === undefined) return undefined;
  const opacity = clamp(sceneNumber(glow.opacity) ?? 1, 0, 1);
  const ink = opacity >= 1 ? color : `color-mix(in srgb, ${color} ${Math.round(opacity * 100)}%, transparent)`;
  return `drop-shadow(0 0 ${clamp(radius, 0, 200)}px ${ink})`;
}

/** `gradient` as a CSS `linear-gradient()`: the contract's 0 degrees runs left to right, 90 top to bottom. */
export function gradientImage(value: unknown): string | undefined {
  const gradient = asRecord(value);
  if (!gradient || !Array.isArray(gradient.colors)) return undefined;
  const raw = gradient.colors;
  let count = 0;
  let first = "";
  let stopList = "";
  for (let i = 0; i < raw.length && count < 16; i += 1) {
    const color = sceneColor(raw[i]);
    if (!color) continue;
    if (count === 0) {
      first = color;
      stopList = color;
    } else {
      stopList += `, ${color}`;
    }
    count += 1;
  }
  if (count === 0) return undefined;
  const stops = count === 1 ? `${first}, ${first}` : stopList;
  const angle = (sceneNumber(gradient.angle) ?? 90) + 90;
  return `linear-gradient(${angle}deg, ${stops})`;
}

/** Whether the node's `offset` goes in `transform` (after its rotation, or beside a ZStack `position`)
 * rather than the individual `translate`. */
export function offsetInTransform(props: SceneProps): boolean {
  return (
    offsetTranslate(props.offset) !== undefined &&
    (sceneNumber(props.rotation) !== undefined || scenePosition(props) !== undefined)
  );
}

/** The `offset` prop as a CSS `translate`. */
export function offsetTranslate(value: unknown): string | undefined {
  const offset = asRecord(value);
  if (!offset) return undefined;
  const x = sceneNumber(offset.x) ?? 0;
  const y = sceneNumber(offset.y) ?? 0;
  return x === 0 && y === 0 && !("x" in offset || "y" in offset) ? undefined : `${x}px ${y}px`;
}
