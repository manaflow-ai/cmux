// The markdown editor's look: one typed set of CSS custom properties (`--cmux-md-*`), each with a
// default, fed from the `markdown` section of cmux.json (the host passes it in the page config and
// re-sends it on change), then the user stylesheet `<cmux.json dir>/markdown/theme.css` applied last.
// Cascade: the defaults (styles.css, `:where(:root)`, no specificity) < settings (`:root`) <
// theme.css (after it). Fonts follow the app by default: the body uses the system UI font as every
// page does (pageBase.css), code the terminal font the host's appearance sets
// (`--cmux-diff-code-font-family`, appearance.ts), as in the diff viewer.
import type { DiffViewerAppearance } from "../../appearance";
import { guardedStylesheet } from "../../surfaces/stylesheetGuard";

/** Every `--cmux-md-*` property and its default. styles.css declares the same defaults. */
export const MARKDOWN_STYLE_DEFAULTS = {
  "--cmux-md-font-family": "var(--font-ui)",
  "--cmux-md-font-size": "16px",
  "--cmux-md-font-weight": "400",
  "--cmux-md-line-height": "1.6",
  "--cmux-md-text-color": "var(--page-text)",
  "--cmux-md-muted-color": "var(--page-text-2)",
  "--cmux-md-faint-color": "var(--page-text-3)",
  "--cmux-md-border-color": "var(--page-separator)",
  "--cmux-md-heading-font-family": "var(--cmux-md-font-family)",
  "--cmux-md-heading-weight": "600",
  "--cmux-md-heading-line-height": "1.25",
  "--cmux-md-heading-color": "var(--cmux-md-text-color)",
  "--cmux-md-heading-rule": "1px solid var(--cmux-md-border-color)",
  "--cmux-md-h1-size": "2em",
  "--cmux-md-h2-size": "1.5em",
  "--cmux-md-h3-size": "1.25em",
  "--cmux-md-h4-size": "1.1em",
  "--cmux-md-h5-size": "1em",
  "--cmux-md-h6-size": "0.9em",
  "--cmux-md-code-font-family": "var(--cmux-diff-code-font-family, ui-monospace, SFMono-Regular, Menlo, monospace)",
  "--cmux-md-code-scale": "0.875",
  "--cmux-md-code-inline-size": "calc(var(--cmux-md-code-scale) * 1em)",
  "--cmux-md-code-block-size": "calc(var(--cmux-md-font-size) * var(--cmux-md-code-scale))",
  "--cmux-md-code-line-height": "1.55",
  "--cmux-md-code-background": "color-mix(in srgb, var(--page-text) 5%, transparent)",
  "--cmux-md-code-radius": "var(--ds-radius-2xl)",
  "--cmux-md-content-width": "72ch",
  "--cmux-md-page-padding": "32px",
  "--cmux-md-paragraph-spacing": "1em",
  "--cmux-md-list-spacing": "0.25em",
  "--cmux-md-list-indent": "1.8em",
  "--cmux-md-link-color": "var(--cmux-accent, currentColor)",
  "--cmux-md-quote-color": "var(--cmux-md-muted-color)",
  "--cmux-md-quote-border": "3px solid var(--cmux-md-border-color)",
  "--cmux-md-table-border": "1px solid var(--cmux-md-border-color)",
  "--cmux-md-table-header-background": "var(--cmux-md-code-background)",
  "--cmux-md-task-checked-color": "var(--cmux-diff-accent, var(--cmux-md-text-color))",
  "--cmux-md-task-check-color": "var(--cmux-on-accent, var(--cmux-surface-solid, Canvas))",
  "--cmux-md-selection-color":
    "var(--cmux-text-selection, color-mix(in srgb, var(--cmux-md-link-color) 28%, transparent))",
  "--cmux-md-caret-color": "var(--cmux-caret, var(--cmux-md-text-color))",
  "--cmux-md-footnote-size": "0.9em",
  "--cmux-md-superscript-size": "0.75em",
  "--cmux-md-ui-font-size": "13px",
  "--cmux-md-toolbar-font-size": "12px",
  "--cmux-md-accent-background": "color-mix(in srgb, var(--page-text) 8%, transparent)",
  "--cmux-md-banner-background": "light-dark(rgb(255 196 0 / 0.16), rgb(255 196 0 / 0.12))",
  "--cmux-md-error-color": "light-dark(#b42318, #ff8a80)",
  "--cmux-md-link-broken-color": "var(--cmux-md-error-color)",
  "--cmux-md-popover-background": "var(--surface-popup)",
  "--cmux-md-popover-shadow": "0 6px 24px rgb(0 0 0 / 0.18)",
  "--cmux-md-popover-font-size": "12px",
} as const;

export type MarkdownStyleVariable = keyof typeof MARKDOWN_STYLE_DEFAULTS;

/** A color for both schemes, or one per scheme. */
export type MarkdownColor = string | { light?: string; dark?: string };

/**
 * The `markdown` section of cmux.json. Every key is optional; a missing or invalid one keeps its
 * default. Numbers are pixels where a length is meant (sizes, width, padding) and unitless for
 * line heights and weights; strings are CSS values.
 */
export interface MarkdownSettings {
  /** `markdown.defaultMode`: the mode a file opens in, `"rich"` (default) or `"source"`. */
  defaultMode?: "rich" | "source";
  /** `markdown.toolbar`: show the toolbar (file, save status, mode switch). Default true. */
  toolbar?: boolean;
  /** `markdown.tables`: a wide table scrolls sideways in its own box (default) or wraps to the column. */
  tables?: MarkdownTables;
  /** `markdown.theme`: follow the app (default), or always light or always dark paper. */
  theme?: MarkdownTheme;
  font?: {
    family?: string;
    /** The body font when `family` is unset: the system font (default), a serif or the code font. */
    preset?: MarkdownFontPreset;
    size?: number | string;
    weight?: number | string;
    lineHeight?: number | string;
  };
  headings?: {
    family?: string;
    weight?: number | string;
    lineHeight?: number | string;
    /** Each level `scale` times the next: h5 is 1em, h1 `scale^4`, h6 `1/scale`. */
    scale?: number;
    /** h1 through h6 in em; wins over `scale`. */
    sizes?: Array<number | string>;
    color?: MarkdownColor;
  };
  code?: {
    family?: string;
    /** Inline code, relative to the text (em) or a CSS size. */
    inlineSize?: number | string;
    /**
     * Code (blocks and inline) as a share of the body text size: 0.875 by default, as GitHub's 85%.
     * A monospaced font looks bigger than a proportional one at the same size, so code stays a bit
     * smaller than the text whatever the text size is.
     */
    scale?: number;
    /** Code blocks at a fixed size, in pixels or a CSS size; wins over `scale` for blocks. */
    blockSize?: number | string;
    lineHeight?: number | string;
    background?: MarkdownColor;
    /** `"terminal"` (default: the terminal palette, as the diff viewer), a Shiki theme name, or one per scheme. */
    theme?: string | { light?: string; dark?: string };
  };
  layout?: {
    /**
     * The widest the reading column gets, in characters (`ch` of the body font), 30 to 1000. The
     * column stays centered with margins when the pane is wider. Wins over `maxWidth`.
     */
    width?: number;
    /** The column fills the pane; wins over `width` and `maxWidth`. */
    fullWidth?: boolean;
    maxWidth?: number | string;
    padding?: number | string;
  };
  /** `paragraph` as a number is in em (the gap scales with the text); the others are pixels. */
  spacing?: { paragraph?: number | string; list?: number | string; listIndent?: number | string };
  colors?: {
    text?: MarkdownColor;
    link?: MarkdownColor;
    quote?: MarkdownColor;
    quoteBorder?: MarkdownColor;
    tableBorder?: MarkdownColor;
    tableHeader?: MarkdownColor;
    selection?: MarkdownColor;
    caret?: MarkdownColor;
    taskChecked?: MarkdownColor;
  };
}

export type MarkdownTables = "scroll" | "wrap";
export type MarkdownTheme = "app" | "light" | "dark";
export type MarkdownFontPreset = "system" | "serif" | "mono";

/** The body font stack of each preset (`markdown.font.preset`). */
export const MARKDOWN_FONT_PRESETS: Record<MarkdownFontPreset, string> = {
  system: MARKDOWN_STYLE_DEFAULTS["--cmux-md-font-family"],
  serif: '"New York", ui-serif, "Iowan Old Style", Georgia, serif',
  mono: "var(--cmux-md-code-font-family)",
};

/**
 * The reading options the Reading Settings popover and the Settings window edit: each one's
 * `markdown.*` key, default and range. The Swift schema (MarkdownViewerSettingsSchema) lists the
 * same keys, defaults and ranges.
 */
export const MARKDOWN_READING = {
  width: { key: "markdown.layout.width", default: 72, min: 30, max: 1000, step: 1, bigStep: 10 },
  fullWidth: { key: "markdown.layout.fullWidth", default: false },
  fontSize: { key: "markdown.font.size", default: 16, min: 8, max: 40, step: 1 },
  fontPreset: { key: "markdown.font.preset", default: "system" as MarkdownFontPreset },
  lineHeight: { key: "markdown.font.lineHeight", default: 1.6, min: 1, max: 2.4, step: 0.05 },
  paragraph: { key: "markdown.spacing.paragraph", default: 1, min: 0, max: 3, step: 0.1 },
  codeScale: { key: "markdown.code.scale", default: 0.875, min: 0.6, max: 1.25, step: 0.025 },
  tables: { key: "markdown.tables", default: "scroll" as MarkdownTables },
  theme: { key: "markdown.theme", default: "app" as MarkdownTheme },
} as const;

export type MarkdownReadingOption = keyof typeof MARKDOWN_READING;

/** One reading option's value now: the setting when valid, else its default. */
export interface MarkdownReadingValues {
  width: number;
  fullWidth: boolean;
  fontSize: number;
  fontPreset: MarkdownFontPreset;
  lineHeight: number;
  paragraph: number;
  codeScale: number;
  tables: MarkdownTables;
  theme: MarkdownTheme;
}

const EMPTY_RECORD: Record<string, unknown> = {};
const NUMBER_PX_RE = /^\d+(\.\d+)?(px)?$/;
const THOUSANDS_COMMA_RE = /(\d),(\d{3})(?!\d)/g;
const COMMA_RE = /,/g;
const TIMES_RE = /×/g;
const DIVIDE_RE = /÷/g;
const WHITESPACE_CHAR_RE = /^\s/;
const FONT_PRESET_CHOICES = ["system", "serif", "mono"] as const;
const TABLE_CHOICES = ["scroll", "wrap"] as const;
const THEME_CHOICES = ["app", "light", "dark"] as const;
const HEADING_LEVELS = [
  "--cmux-md-h1-size",
  "--cmux-md-h2-size",
  "--cmux-md-h3-size",
  "--cmux-md-h4-size",
  "--cmux-md-h5-size",
  "--cmux-md-h6-size",
] as const;

const numberIn = (value: unknown, option: { default: number; min: number; max: number }): number => {
  const parsed = typeof value === "string" && NUMBER_PX_RE.test(value.trim()) ? Number.parseFloat(value) : value;
  return typeof parsed === "number" && Number.isFinite(parsed)
    ? Math.min(option.max, Math.max(option.min, parsed))
    : option.default;
};

const oneOf = <T extends string>(value: unknown, choices: readonly T[], fallback: T): T =>
  typeof value === "string" && (choices as readonly string[]).includes(value) ? (value as T) : fallback;

/** The reading options as the popover shows them (a CSS string it cannot show reads as the default). */
export function markdownReadingValues(settings: unknown): MarkdownReadingValues {
  const r = MARKDOWN_READING;
  const root = object(settings);
  if (root === EMPTY_RECORD) {
    return {
      width: r.width.default,
      fullWidth: r.fullWidth.default,
      fontSize: r.fontSize.default,
      fontPreset: r.fontPreset.default,
      lineHeight: r.lineHeight.default,
      paragraph: r.paragraph.default,
      codeScale: r.codeScale.default,
      tables: r.tables.default,
      theme: r.theme.default,
    };
  }
  const font = object(root.font);
  const layout = object(root.layout);
  const spacing = object(root.spacing);
  const code = object(root.code);
  return {
    width: layout === EMPTY_RECORD ? r.width.default : Math.round(numberIn(layout.width, r.width)),
    fullWidth: layout !== EMPTY_RECORD && layout.fullWidth === true,
    fontSize: font === EMPTY_RECORD ? r.fontSize.default : numberIn(font.size, r.fontSize),
    fontPreset:
      font === EMPTY_RECORD ? r.fontPreset.default : oneOf(font.preset, FONT_PRESET_CHOICES, r.fontPreset.default),
    lineHeight: font === EMPTY_RECORD ? r.lineHeight.default : numberIn(font.lineHeight, r.lineHeight),
    paragraph: spacing === EMPTY_RECORD ? r.paragraph.default : numberIn(spacing.paragraph, r.paragraph),
    codeScale: code === EMPTY_RECORD ? r.codeScale.default : numberIn(code.scale, r.codeScale),
    tables: oneOf(root.tables, TABLE_CHOICES, r.tables.default),
    theme: oneOf(root.theme, THEME_CHOICES, r.theme.default),
  };
}

/** A text width in characters, rounded and kept in the range (an out-of-range value takes the nearest end). */
export function clampWidth(value: number): number {
  const { min, max } = MARKDOWN_READING.width;
  return Math.min(max, Math.max(min, Math.round(value)));
}

/**
 * The text width presets (the Reading Settings menu next to the width field, as Word's page margin
 * presets): each a width in characters, or the whole pane. Any other width is "custom".
 */
export const MARKDOWN_WIDTH_PRESETS = [
  { id: "narrow", width: 56 },
  { id: "comfortable", width: 72 },
  { id: "wide", width: 100 },
  { id: "extraWide", width: 160 },
  { id: "ultraWide", width: 300 },
  { id: "fullWidth" },
] as const;

export type MarkdownWidthPreset = (typeof MARKDOWN_WIDTH_PRESETS)[number]["id"] | "custom";

/** The preset the values match: full width, a preset width, else custom. */
export function markdownWidthPreset(values: { width: number; fullWidth: boolean }): MarkdownWidthPreset {
  if (values.fullWidth) return "fullWidth";
  switch (values.width) {
    case 56:
      return "narrow";
    case 72:
      return "comfortable";
    case 100:
      return "wide";
    case 160:
      return "extraWide";
    case 300:
      return "ultraWide";
    default:
      return "custom";
  }
}

let widthSource = "";
let widthLen = 0;
let widthAt = 0;
let widthChPixels = 1;

function widthSkipSpace(): void {
  while (widthAt < widthLen && widthSource.charCodeAt(widthAt) === 32) widthAt += 1;
}

function widthFactor(): number {
  widthSkipSpace();
  if (widthAt >= widthLen) return Number.NaN;
  const ch = widthSource.charCodeAt(widthAt);
  if (ch === 45) {
    widthAt += 1;
    return -widthFactor();
  }
  if (ch === 40) {
    widthAt += 1;
    const value = widthExpression();
    if (Number.isNaN(value)) return Number.NaN;
    widthSkipSpace();
    if (widthAt >= widthLen || widthSource.charCodeAt(widthAt++) !== 41) return Number.NaN;
    return value;
  }
  const numStart = widthAt;
  let intVal = 0;
  let intDigits = 0;
  let hasDot = false;
  let fracDigits = 0;
  while (widthAt < widthLen) {
    const c = widthSource.charCodeAt(widthAt);
    if (c >= 48 && c <= 57) {
      intVal = intVal * 10 + (c - 48);
      intDigits += 1;
      widthAt += 1;
    } else {
      break;
    }
  }
  if (widthAt < widthLen && widthSource.charCodeAt(widthAt) === 46) {
    hasDot = true;
    widthAt += 1;
    while (widthAt < widthLen) {
      const c = widthSource.charCodeAt(widthAt);
      if (c >= 48 && c <= 57) {
        fracDigits += 1;
        widthAt += 1;
      } else {
        break;
      }
    }
  }
  if (intDigits === 0 && fracDigits === 0) return Number.NaN;
  const number = !hasDot && intDigits <= 15 ? intVal : Number.parseFloat(widthSource.slice(numStart, widthAt));
  while (widthAt < widthLen) {
    const c = widthSource.charCodeAt(widthAt);
    if (c === 32 || (c >= 9 && c <= 13)) {
      widthAt += 1;
    } else if (c >= 128 && WHITESPACE_CHAR_RE.test(widthSource[widthAt]!)) {
      widthAt += 1;
    } else {
      break;
    }
  }
  if (widthAt + 1 < widthLen) {
    const u0 = widthSource.charCodeAt(widthAt);
    const u1 = widthSource.charCodeAt(widthAt + 1);
    if ((u0 === 99 || u0 === 67) && (u1 === 104 || u1 === 72)) {
      widthAt += 2;
      return number;
    }
    if ((u0 === 112 || u0 === 80) && (u1 === 116 || u1 === 84 || u1 === 120 || u1 === 88)) {
      widthAt += 2;
      return number / widthChPixels;
    }
  }
  return number;
}

function widthTerm(): number {
  let value = widthFactor();
  if (Number.isNaN(value)) return Number.NaN;
  for (widthSkipSpace(); widthAt < widthLen; widthSkipSpace()) {
    const op = widthSource.charCodeAt(widthAt);
    if (op !== 42 && op !== 47) break;
    widthAt += 1;
    const right = widthFactor();
    if (Number.isNaN(right)) return Number.NaN;
    value = op === 42 ? value * right : value / right;
  }
  return value;
}

function widthExpression(): number {
  let value = widthTerm();
  if (Number.isNaN(value)) return Number.NaN;
  for (widthSkipSpace(); widthAt < widthLen; widthSkipSpace()) {
    const op = widthSource.charCodeAt(widthAt);
    if (op !== 43 && op !== 45) break;
    widthAt += 1;
    const right = widthTerm();
    if (Number.isNaN(right)) return Number.NaN;
    value = op === 43 ? value + right : value - right;
  }
  return value;
}

/**
 * Reads what the user typed in the width field, as a design tool's number field does: a number
 * (characters), a number with a unit (`120ch`, `1600pt`, `1600px`; a point is a CSS pixel here), or
 * simple arithmetic over those (`72*2`, `1200pt + 10ch`, `(100 + 60) / 2`). `chPixels` is the width
 * of one character of the body font in CSS pixels, for `pt`/`px`. Returns the width in characters,
 * not yet clamped, or null when the text is not a width.
 */
export function parseWidthInput(text: string, chPixels: number): number | null {
  let source = text.trim();
  if (!source) return null;
  // 1,600 is a thousands separator; 90,5 a decimal comma.
  if (source.includes(",")) {
    source = source.replace(THOUSANDS_COMMA_RE, "$1$2").replace(COMMA_RE, ".");
  }
  if (source.includes("×")) source = source.replace(TIMES_RE, "*");
  if (source.includes("÷")) source = source.replace(DIVIDE_RE, "/");
  if (source.length > 80) return null;
  widthSource = source;
  widthLen = source.length;
  widthAt = 0;
  widthChPixels = chPixels;
  const value = widthExpression();
  if (Number.isNaN(value)) return null;
  widthSkipSpace();
  return widthAt === widthLen && Number.isFinite(value) ? value : null;
}

/** The width of one character (`0`) of the reading column's font, in CSS pixels. */
export function measureCharacterWidth(doc: Document = document): number {
  const column = doc.querySelector(".md-doc") ?? doc.body;
  const probe = doc.createElement("span");
  probe.textContent = "0".repeat(100);
  probe.style.cssText = "position:absolute;visibility:hidden;white-space:pre;font:inherit";
  column.append(probe);
  const width = probe.getBoundingClientRect().width / 100;
  probe.remove();
  return width > 0 ? width : 8.8;
}

/** A CSS value the page accepts from settings: no rule or tag breakouts, not empty, short. */
export function cssValue(value: unknown): string | null {
  if (typeof value === "number") return Number.isFinite(value) ? String(value) : null;
  if (typeof value !== "string") return null;
  const text = value.trim();
  const len = text.length;
  if (len === 0 || len > 300) return null;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 59 || c === 123 || c === 125 || c === 60 || c === 62 || c === 92) return null;
    if (c === 47 && i + 1 < len && text.charCodeAt(i + 1) === 42) return null;
  }
  return text;
}

const length = (value: unknown, unit = "px"): string | null =>
  typeof value === "number" ? (Number.isFinite(value) && value >= 0 ? `${value}${unit}` : null) : cssValue(value);

function color(value: unknown): string | null {
  if (value && typeof value === "object") {
    const pair = value as { light?: unknown; dark?: unknown };
    const light = cssValue(pair.light);
    const dark = cssValue(pair.dark);
    if (light && dark) return `light-dark(${light}, ${dark})`;
    return light ?? dark;
  }
  return cssValue(value);
}

const object = (value: unknown): Record<string, unknown> =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : EMPTY_RECORD;

function validCodeThemeName(value: unknown): string | null {
  if (typeof value !== "string" || value.length === 0) return null;
  for (let i = 0; i < value.length; i += 1) {
    const c = value.charCodeAt(i);
    const ok = (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 45;
    if (!ok) return null;
  }
  return value;
}

/** The `--cmux-md-*` values the settings set (only those; the rest keep their defaults). */
export function markdownStyleVariables(settings: unknown): Partial<Record<MarkdownStyleVariable, string>> {
  const out: Partial<Record<MarkdownStyleVariable, string>> = {};
  const root = object(settings);
  if (root === EMPTY_RECORD) return out;
  const font = object(root.font);
  if (font !== EMPTY_RECORD) {
    const preset =
      typeof font.preset === "string" ? MARKDOWN_FONT_PRESETS[font.preset as MarkdownFontPreset] : undefined;
    const fontFamily = cssValue(font.family) ?? (preset && font.preset !== "system" ? preset : null);
    if (fontFamily !== null) out["--cmux-md-font-family"] = fontFamily;
    const fontSize = length(font.size);
    if (fontSize !== null) out["--cmux-md-font-size"] = fontSize;
    const fontWeight = cssValue(font.weight);
    if (fontWeight !== null) out["--cmux-md-font-weight"] = fontWeight;
    const lineHeight = cssValue(font.lineHeight);
    if (lineHeight !== null) out["--cmux-md-line-height"] = lineHeight;
  }
  const headings = object(root.headings);
  if (headings !== EMPTY_RECORD) {
    const headingFamily = cssValue(headings.family);
    if (headingFamily !== null) out["--cmux-md-heading-font-family"] = headingFamily;
    const headingWeight = cssValue(headings.weight);
    if (headingWeight !== null) out["--cmux-md-heading-weight"] = headingWeight;
    const headingLineHeight = cssValue(headings.lineHeight);
    if (headingLineHeight !== null) out["--cmux-md-heading-line-height"] = headingLineHeight;
    const headingColor = color(headings.color);
    if (headingColor !== null) out["--cmux-md-heading-color"] = headingColor;
    const scale =
      typeof headings.scale === "number" && headings.scale >= 1 && headings.scale <= 3 ? headings.scale : null;
    const sizes = Array.isArray(headings.sizes) ? headings.sizes : null;
    if (sizes !== null || scale !== null) {
      for (let index = 0; index < 6; index += 1) {
        const explicit = sizes && sizes[index] !== undefined ? length(sizes[index], "em") : null;
        const value = explicit ?? (scale ? `${Number((scale ** (4 - index)).toFixed(3))}em` : null);
        if (value !== null) out[HEADING_LEVELS[index]!] = value;
      }
    }
  }
  const code = object(root.code);
  if (code !== EMPTY_RECORD) {
    const codeFamily = cssValue(code.family);
    if (codeFamily !== null) out["--cmux-md-code-font-family"] = codeFamily;
    if (typeof code.scale === "number" && Number.isFinite(code.scale))
      out["--cmux-md-code-scale"] = String(numberIn(code.scale, MARKDOWN_READING.codeScale));
    const codeInlineSize = length(code.inlineSize, "em");
    if (codeInlineSize !== null) out["--cmux-md-code-inline-size"] = codeInlineSize;
    const codeBlockSize = length(code.blockSize);
    if (codeBlockSize !== null) out["--cmux-md-code-block-size"] = codeBlockSize;
    const codeLineHeight = cssValue(code.lineHeight);
    if (codeLineHeight !== null) out["--cmux-md-code-line-height"] = codeLineHeight;
    const codeBackground = color(code.background);
    if (codeBackground !== null) out["--cmux-md-code-background"] = codeBackground;
  }
  const layout = object(root.layout);
  if (layout !== EMPTY_RECORD) {
    const width =
      typeof layout.width === "number" && Number.isFinite(layout.width) ? `${clampWidth(layout.width)}ch` : null;
    const contentWidth = layout.fullWidth === true ? "none" : (width ?? length(layout.maxWidth));
    if (contentWidth !== null) out["--cmux-md-content-width"] = contentWidth;
    const pagePadding = length(layout.padding);
    if (pagePadding !== null) out["--cmux-md-page-padding"] = pagePadding;
  }
  const spacing = object(root.spacing);
  if (spacing !== EMPTY_RECORD) {
    const paragraphSpacing = length(spacing.paragraph, "em");
    if (paragraphSpacing !== null) out["--cmux-md-paragraph-spacing"] = paragraphSpacing;
    const listSpacing = length(spacing.list);
    if (listSpacing !== null) out["--cmux-md-list-spacing"] = listSpacing;
    const listIndent = length(spacing.listIndent);
    if (listIndent !== null) out["--cmux-md-list-indent"] = listIndent;
  }
  const colors = object(root.colors);
  if (colors !== EMPTY_RECORD) {
    const textColor = color(colors.text);
    if (textColor !== null) out["--cmux-md-text-color"] = textColor;
    const linkColor = color(colors.link);
    if (linkColor !== null) out["--cmux-md-link-color"] = linkColor;
    const quoteColor = color(colors.quote);
    if (quoteColor !== null) out["--cmux-md-quote-color"] = quoteColor;
    const quoteBorder = color(colors.quoteBorder);
    if (quoteBorder) out["--cmux-md-quote-border"] = `3px solid ${quoteBorder}`;
    const tableBorder = color(colors.tableBorder);
    if (tableBorder) out["--cmux-md-table-border"] = `1px solid ${tableBorder}`;
    const tableHeader = color(colors.tableHeader);
    if (tableHeader !== null) out["--cmux-md-table-header-background"] = tableHeader;
    const selectionColor = color(colors.selection);
    if (selectionColor !== null) out["--cmux-md-selection-color"] = selectionColor;
    const caretColor = color(colors.caret);
    if (caretColor !== null) out["--cmux-md-caret-color"] = caretColor;
    const taskChecked = color(colors.taskChecked);
    if (taskChecked !== null) out["--cmux-md-task-checked-color"] = taskChecked;
    // The on-accent ink suits only the theme accent: a custom fill takes the page color as its check.
    if (taskChecked) out["--cmux-md-task-check-color"] = "var(--cmux-surface-solid, Canvas)";
  }
  return out;
}

/** The settings' default mode, toolbar flag, table layout and paper theme. */
export function markdownBehavior(settings: unknown): {
  defaultMode: "rich" | "source";
  toolbar: boolean;
  tables: MarkdownTables;
  theme: MarkdownTheme;
} {
  const root = object(settings);
  return {
    defaultMode: root.defaultMode === "source" ? "source" : "rich",
    toolbar: root.toolbar !== false,
    tables: oneOf(root.tables, TABLE_CHOICES, "scroll"),
    theme: oneOf(root.theme, THEME_CHOICES, "app"),
  };
}

/** The code theme setting: `"terminal"` or Shiki theme names per scheme. */
export function markdownCodeTheme(settings: unknown): { light: string; dark: string } {
  const code = object(settings).code;
  const theme = code ? object(code).theme : undefined;
  if (theme && typeof theme === "object") {
    const pair = theme as { light?: unknown; dark?: unknown };
    const light = validCodeThemeName(pair.light);
    return { light: light ?? "terminal", dark: validCodeThemeName(pair.dark) ?? light ?? "terminal" };
  }
  const single = validCodeThemeName(theme) ?? "terminal";
  return { light: single, dark: single };
}

const SETTINGS_STYLE = "cmux-md-settings";
const THEME_STYLE = "cmux-md-theme";

function styleElement(doc: Document, id: string): HTMLStyleElement {
  let style = doc.getElementById(id) as HTMLStyleElement | null;
  if (!style) {
    style = doc.createElement("style");
    style.id = id;
  }
  // Last in <head> each time, so it follows every page stylesheet (dev injects styles late).
  doc.head.append(style);
  return style;
}

/**
 * Applies a look to the page in place (no reload): the settings' `--cmux-md-*` values, then the
 * user's theme.css after them. `themeCSS` undefined keeps the current stylesheet; "" clears it.
 */
export function applyMarkdownLook(settings: unknown, themeCSS: string | undefined, doc: Document = document): void {
  const variables = markdownStyleVariables(settings);
  let body = "";
  for (const name in variables) {
    const value = variables[name as MarkdownStyleVariable];
    if (value !== undefined) body += body ? `\n  ${name}: ${value};` : `  ${name}: ${value};`;
  }
  styleElement(doc, SETTINGS_STYLE).textContent = body ? `:root {\n${body}\n}\n` : "";
  const theme = styleElement(doc, THEME_STYLE);
  if (themeCSS !== undefined) {
    // cmux.stylesheetGuard/1: a theme.css that would load something by address keeps the last good one.
    delete theme.dataset.refused;
    theme.textContent = guardedStylesheet(themeCSS, theme.textContent ?? "", (why) => {
      theme.dataset.refused = why;
    });
  }
  const behavior = markdownBehavior(settings);
  doc.documentElement.dataset.cmuxMdToolbar = String(behavior.toolbar);
  doc.documentElement.dataset.cmuxMdTables = behavior.tables;
  doc.documentElement.dataset.cmuxMdTheme = behavior.theme;
}

/** The store surface `bindMarkdownLook` follows (MarkdownStore). */
export interface LookSource {
  subscribe(listener: () => void): () => void;
  getState(): {
    phase: string;
    look: { settings: unknown; themeCSS: string | undefined; appearance: DiffViewerAppearance | undefined };
  };
}

/**
 * Applies the store's look to the page whenever it changes, in place: the CSS variables and
 * theme.css at once, the terminal appearance through `appearance`, and a code theme change (not the
 * first one, which the highlighter starts with) through `codeTheme`. Returns the unsubscribe.
 */
export function bindMarkdownLook(
  store: LookSource,
  apply: {
    appearance?(appearance: DiffViewerAppearance): void;
    codeTheme?(names: { light: string; dark: string }, appearance: DiffViewerAppearance | undefined): void;
  } = {},
  doc: Document = document,
): () => void {
  let applied: unknown = null;
  let codeKey = "";
  let lastLight = "";
  let lastDark = "";
  let lastAppearance: DiffViewerAppearance | undefined;
  const update = () => {
    const { look, phase } = store.getState();
    if (phase !== "ready" || look === applied) return;
    applied = look;
    if (look.appearance) apply.appearance?.(look.appearance);
    applyMarkdownLook(look.settings, look.themeCSS ?? "", doc);
    const names = markdownCodeTheme(look.settings);
    if (codeKey !== "" && names.light === lastLight && names.dark === lastDark && look.appearance === lastAppearance) {
      return;
    }
    const key = JSON.stringify([names, look.appearance ?? null]);
    lastLight = names.light;
    lastDark = names.dark;
    lastAppearance = look.appearance;
    if (key === codeKey) return;
    const first = codeKey === "";
    codeKey = key;
    if (!first) apply.codeTheme?.(names, look.appearance);
  };
  update();
  return store.subscribe(update);
}
