/**
 * Design-token ratchet for first-party webview surfaces.
 *
 * New literal spacing and control sizes must use the adopted scale. Existing debt is in
 * design-tokens-baseline.jsonl and can only shrink with --update-baseline. Glass fills use the
 * resolver of check-glass-never-opaque, including named floating surfaces still migrating to `.ui-glass`.
 *
 * Token literals (design/grid.md, tokens.md, motion-scale.json), in CSS and TSX inline `style={{}}`,
 * outside the token files (pages/shared/desktop.css, generated CSS) and custom property definitions:
 *   color        raw #hex or rgb()/rgba()/hsl()/hsla()/hwb()/lab()/lch()/oklab()/oklch()/color() literal
 *                that is not a var() fallback and takes no var() argument.
 *   spacing      padding/gap, margin and inset/top/right/bottom/left off 0/4/8/12/16/24/32/40/48/56.
 *   radius       border-radius off 0/4/6/8/12/16 (menu 5 comes from --cmux-menu-*; >= 999px is a capsule).
 *   font-weight  anything but 400/600; 700 for monograms is in the baseline.
 *   duration     a literal transition/animation duration other than 0, not var(--cmux-motion-*).
 *   easing       cubic-bezier() or ease/ease-in/ease-out/ease-in-out, not var(--cmux-ease-out).
 *   transition-all  `transition: all ...` or `transition-property: all` animates layout properties
 *                too, so a later width change moves unintentionally. Name the properties. No baseline row holds one.
 *   motion-literal  a TS/TSX file (tests and galleries too) typing a motion-scale step or curve instead of
 *                importing it from motion/scale.generated.ts (see scriptMotionFindings).
 * Font sizes belong to scripts/cmux-next/check-type-scale.py.
 * A migration PR shrinks the baseline with `bun scripts/check-design-tokens.ts --update-baseline`,
 * which refuses to grow any count.
 *
 * Token-only surfaces (TOKEN_ONLY_FILES): visible elements built from references, spec and tokens alone
 * (Leo, 2026-11-10, on the unread marker: "make it look integrated and all that ... don't introduce any
 * random stuff"; cmuxterm-hq docs/handbook/feature-thrown-in-without-design.md). No baseline, and stricter:
 * a literal colour, duration or easing is refused even as a var() fallback or in a custom property, a
 * radius must be a token, and a TSX file holds no colour literal. A new visible element adds its files here.
 */
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import {
  isNumericLiteral,
  isStringLiteral,
  jsxTextStart,
  lineNumberAt,
  logicalAncestorIndex,
  parseOxc,
  stringLikeText,
  unwrapChain,
  runOxcWorkers,
  walkOxcStack,
  type IndexedItem,
  type OxcNode,
  type ParsedOxcFile,
} from "./oxcAst";
import { fillKind, glassContextRules, targetsRequiredGlass, type Block } from "./check-glass-never-opaque";
import { isIconSelector } from "./check-icon-scale";
import { shrinkVerdict, splitShrink } from "./ratchet-shrink.mjs";
import {
  designTokens,
  GLOBAL_TOKEN_SHEETS,
  normalizePxMs,
  propertyFamily,
  tokenFor,
  type TokenFamily,
} from "./design-token-values";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const SRC = join(ROOT, "src");
const BASELINE = join(dirname(fileURLToPath(import.meta.url)), "design-tokens-baseline.jsonl");
const SPACING = new Set([0, 4, 8, 12, 16, 24, 32]);
/** Margins and positioned insets may also use the layout gaps (design/grid.md). */
const LAYOUT_SPACING = new Set([...SPACING, 40, 48, 56]);
const RADIUS = new Set([0, 4, 6, 8, 12, 16]);
const CAPSULE_RADIUS = 999;
const WEIGHTS = new Set(["400", "600", "normal"]);
/** Token definitions and generated sheets, the only places for these literals. */
const TOKEN_FILES = new Set(["pages/shared/desktop.css"]);
const CONTROL_HEIGHT = new Set([0, 20, 24, 28, 32]);
// Icon box heights follow the icon scale (design/grid.md: 12, 14, 16, 20), owned by check-icon-scale.ts.
const ICON_HEIGHT = new Set([...CONTROL_HEIGHT, 12, 14, 16]);
const CSS_ROOTS = ["."];
const ROOT_FILES: string[] = [];
const NAMED_GLASS = /\.(?:nt-box|acpmux-env-panel|acpmux-composer-strip|acpmux-composer)\b/;
const SPACING_PROPERTY = /^(?:padding(?:-(?:block|inline|top|right|bottom|left))?|gap|row-gap|column-gap)$/;
const HEIGHT_PROPERTY = /^(?:height|min-height)$/;
const LAYOUT_PROPERTY =
  /^(?:margin(?:-(?:block|inline|top|right|bottom|left)(?:-(?:start|end))?)?|inset(?:-(?:block|inline)(?:-(?:start|end))?)?|top|right|bottom|left)$/;
const RADIUS_PROPERTY = /^border(?:-(?:top|bottom|start|end)-(?:left|right|start|end))?-radius$/;
const DURATION_PROPERTY = /^(?:transition|animation)(?:-duration)?$/;
const EASING_PROPERTY = /^(?:transition|animation)(?:-timing-function)?$/;
const TRANSITION_PROPERTY = /^transition(?:-property)?$/;
/** `all` as a transition's property: first word of a comma-separated item. */
const TRANSITION_ALL = /(?:^|,)\s*all(?![\w-])/i;
const COLOR_FUNCTION = /\b(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color)\(/gi;
/** Properties whose strings and idents are not colours (`content: "#1"`). */
const NOT_COLOR_PROPERTY =
  /^(?:(?:-webkit-)?mask(?:-[a-z-]+)?|content|quotes|grid-template-areas|font-feature-settings|font-variation-settings|counter-\w+)$/;
const HEX_COLOR = /#(?:[0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})\b/i;
const REDUCE_MEDIA = /(?<!not\s*)\(\s*prefers-reduced-transparency\s*:\s*reduce\s*\)/;
// Host Reduce Transparency or Liquid Glass off (appearance.liquidGlass, data-glass="off"), outside `:not(...)`.
const REDUCE_ATTR = /(?<!:not\([^)]*)\[data-reduce-transparency\]|(?<!:not\([^)]*)\[data-glass="off"\]/;

export interface Finding {
  file: string;
  kind:
    | "spacing"
    | "height"
    | "opaque-glass"
    | "color"
    | "radius"
    | "font-weight"
    | "duration"
    | "easing"
    | "transition-all"
    | "motion-literal"
    | "token-only"
    | "token-copy";
  selector: string;
  property: string;
  value: string;
  line: number;
  /** token-copy: the token holding the value, and its sheet under src/. */
  token?: string;
  sheet?: string;
}

/** `value` with each var(...) replaced by `\u00a7`, so tokens and fallbacks are not literals. */
function withoutVars(value: string): string {
  let out = "";
  for (let i = 0; i < value.length; i++) {
    if (value.startsWith("var(", i)) {
      let depth = 0;
      for (; i < value.length; i++) {
        if (value[i] === "(") depth++;
        else if (value[i] === ")" && --depth === 0) break;
      }
      out += "\u00a7";
      continue;
    }
    out += value[i];
  }
  return out;
}

/**
 * A raw colour outside var(): a hex, or a colour function with no token argument
 * (`rgb(var(--accent-rgb) / 0.5)` and `color-mix(in srgb, var(--x) 40%, transparent)` compose tokens).
 */
export function hasRawColor(value: string): boolean {
  const bare = withoutVars(value).replace(/url\([^)]*\)/gi, " ");
  if (HEX_COLOR.test(bare)) return true;
  for (const match of bare.matchAll(COLOR_FUNCTION)) {
    let depth = 1;
    let end = (match.index ?? 0) + match[0].length;
    const start = end;
    for (; end < bare.length && depth; end++) {
      if (bare[end] === "(") depth++;
      else if (bare[end] === ")") depth--;
    }
    if (!bare.slice(start, end).includes("\u00a7")) return true;
  }
  return false;
}

function outside(values: number[], allowed: Set<number>, capsule = false): boolean {
  return values.some((number) => {
    const size = Math.abs(number);
    return !allowed.has(size) && !(capsule && size >= CAPSULE_RADIUS);
  });
}

/** The token-literal kind a declaration breaks, if any (spacing/height use their own path). */
export function tokenLiteralKind(property: string, value: string): Finding["kind"] | undefined {
  if (property.startsWith("--")) return undefined;
  if (LAYOUT_PROPERTY.test(property) && outside(pxValues(value), LAYOUT_SPACING)) return "spacing";
  if (RADIUS_PROPERTY.test(property) && outside(pxValues(value), RADIUS, true)) return "radius";
  if (property === "font-weight") {
    const weight = value.trim().toLowerCase();
    if (!WEIGHTS.has(weight) && !/^(?:var\(|inherit|initial|unset|revert)/.test(weight)) return "font-weight";
  }
  if (TRANSITION_PROPERTY.test(property) && TRANSITION_ALL.test(withoutVars(value))) return "transition-all";
  if (DURATION_PROPERTY.test(property)) {
    const times = [...withoutVars(value).matchAll(/(?<![\w.-])(\d*\.?\d+)(ms|s)\b/gi)].map((m) => Number(m[1]));
    if (times.some((time) => time !== 0)) return "duration";
  }
  if (
    EASING_PROPERTY.test(property) &&
    /\bcubic-bezier\(|(?<![\w-])ease(?:-in|-out|-in-out)?(?![\w-])/i.test(withoutVars(value))
  )
    return "easing";
  if (!NOT_COLOR_PROPERTY.test(property) && hasRawColor(value)) return "color";
  return undefined;
}

function cssFiles(): string[] {
  const walk = (dir: string): string[] =>
    readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
      if (entry.isDirectory() && (entry.name === "node_modules" || entry.name === "generated")) return [];
      const path = join(dir, entry.name);
      if (entry.isDirectory()) return walk(path);
      return entry.name.endsWith(".css") ? [path] : [];
    });
  return [...CSS_ROOTS.map((name) => walk(join(SRC, name))), ...ROOT_FILES.map((name) => join(SRC, name))].flat();
}

interface ParsedBlock {
  selector: string;
  context: string[];
  line: number;
  /** `start`/`end`: the declaration's raw span (`property: value`, before `;` or `}`). */
  declarations: { property: string; value: string; line: number; start: number; end: number }[];
}

/** Small CSS scanner keeping selectors and at-rule context, minified sheets included. */
function parse(text: string): ParsedBlock[] {
  const blocks: ParsedBlock[] = [];
  const stack: { prelude: string; block: ParsedBlock }[] = [];
  let buf = "";
  let line = 1;
  let i = 0;
  let segment = 0;
  const flush = () => {
    const raw = buf.trim();
    buf = "";
    const start = segment;
    segment = i + 1;
    const block = stack.at(-1)?.block;
    const colon = raw.indexOf(":");
    if (!block || colon < 1) return;
    block.declarations.push({
      property: raw.slice(0, colon).trim().toLowerCase(),
      value: raw
        .slice(colon + 1)
        .trim()
        .replace(/\s+/g, " ")
        .replace(/\s*!important$/, ""),
      line,
      start,
      end: i,
    });
  };
  while (i < text.length) {
    const ch = text[i];
    if (ch === "/" && text[i + 1] === "*") {
      const end = text.indexOf("*/", i + 2);
      const comment = text.slice(i, end < 0 ? text.length : end + 2);
      line += comment.split("\n").length - 1;
      i = end < 0 ? text.length : end + 2;
      continue;
    }
    if (ch === '"' || ch === "'") {
      const end = text.indexOf(ch, i + 1);
      const literal = text.slice(i, end < 0 ? text.length : end + 1);
      buf += literal;
      line += literal.split("\n").length - 1;
      i = end < 0 ? text.length : end + 1;
      continue;
    }
    if (ch === "\n") line++;
    if (ch === "{") {
      const selector = buf.trim().replace(/\s+/g, " ");
      buf = "";
      const block: ParsedBlock = {
        selector,
        context: stack.map((entry) => entry.prelude),
        line,
        declarations: [],
      };
      blocks.push(block);
      stack.push({ prelude: selector, block });
      segment = i + 1;
    } else if (ch === "}") {
      flush();
      stack.pop();
    } else if (ch === ";") {
      flush();
    } else {
      buf += ch;
    }
    i++;
  }
  return blocks;
}

/**
 * `calc(N * var(--ui-px, 1px))` is N px at the interface scale (ui/popupSurface.css: floating
 * frames follow Text Size), so N is on the scale, not the 1px fallback.
 */
const UI_PX = /calc\(\s*(-?(?:\d+\.?\d*|\.\d+))\s*\*\s*var\(\s*--ui-px\s*(?:,\s*1px\s*)?\)\s*\)/gi;

function pxValues(value: string): number[] {
  const scaled = value.replace(UI_PX, "$1px");
  return [...scaled.matchAll(/(-?(?:\d+\.?\d*|\.\d+))px\b/gi)].map((match) => Number(match[1]));
}

export function isOutsideScale(property: string, value: string, selector = ""): boolean {
  const values = pxValues(value);
  // Tokens do not exempt adjacent literals or fallbacks from the scale.
  if (!values.length) return false;
  const heights = isIconSelector(selector) ? ICON_HEIGHT : CONTROL_HEIGHT;
  const allowed = HEIGHT_PROPERTY.test(property) ? heights : SPACING;
  return values.some((number) => !allowed.has(number));
}

function inReduce(block: ParsedBlock): boolean {
  return [...block.context, block.selector].some((part) => REDUCE_MEDIA.test(part) || REDUCE_ATTR.test(part));
}

function key(finding: Omit<Finding, "line">): string {
  // Key omits the selector so a moved rule keeps its allowance, while a new off-scale value cannot hide in an old bucket.
  return [finding.file, finding.kind, finding.property, finding.value].join("\t");
}

/** Token-only sheets and components (see header), paths under src/. */
export const TOKEN_ONLY_FILES: readonly string[] = [
  "agent-session/acpmux/StartRecovery.tsx",
  "agent-session/acpmux/startRecovery.css",
  "agent-session/acpmux/conversation/unread.css",
  "agent-session/acpmux/conversation/SinceDivider.tsx",
  "agent-session/acpmux/jumpPair.css",
  "agent-session/acpmux/jumpPlace.css",
  // Public kit (kit/index.ts): composed by customization pages, plugins and web pages.
  "kit/kit.css",
  "kit/Row.tsx",
  "kit/List.tsx",
  "kit/Pill.tsx",
  "kit/Avatar.tsx",
  "kit/Field.tsx",
  "kit/GlassMenu.tsx",
  "kit/PopoverButton.tsx",
  "kit/presets/SessionList.tsx",
];
const ANY_DURATION = /(?<![\w.-])\d*\.?\d+m?s\b/i;
const ANY_EASING = /\bcubic-bezier\(|\bsteps\(|\blinear\(|(?<![\w-])ease(?:-in|-out|-in-out)?(?![\w-])/i;
const TOKEN_RADIUS = /^(?:0|50%|inherit|var\(--[\w-]+\))$/;

/** Why `value` is a literal in a token-only file, var() fallbacks included. */
export function tokenOnlyKind(property: string, value: string): string | undefined {
  const bare = value.replace(/url\([^)]*\)/gi, " ");
  if (HEX_COLOR.test(bare)) return "a colour literal";
  // A colour function only around tokens (`rgb(var(--x-rgb) / 0.5)`); color-mix() of var()s is not one.
  for (const match of bare.matchAll(COLOR_FUNCTION)) {
    let depth = 1;
    let end = (match.index ?? 0) + match[0].length;
    const start = end;
    for (; end < bare.length && depth; end++) {
      if (bare[end] === "(") depth++;
      else if (bare[end] === ")") depth--;
    }
    if (!bare.slice(start, end).includes("var(")) return "a colour literal";
  }
  if (/^(?:transition|animation)/.test(property) || property.startsWith("--")) {
    if (ANY_DURATION.test(value)) return "a duration literal";
    if (ANY_EASING.test(value)) return "an easing literal";
  }
  if (RADIUS_PROPERTY.test(property) && !TOKEN_RADIUS.test(value.trim())) return "a radius that is not a token";
  return undefined;
}

/** A token-only file's findings: the ratchet's (no baseline) plus the stricter ones. */
export function tokenOnlyFindings(rel: string, source: string, parsedBlocks?: ParsedBlock[]): Finding[] {
  const findings: Finding[] = [];
  if (rel.endsWith(".css")) {
    for (const block of parsedBlocks ?? parse(source)) {
      for (const declaration of block.declarations) {
        const why = tokenOnlyKind(declaration.property, declaration.value);
        if (why)
          findings.push({
            file: rel,
            kind: "token-only",
            selector: block.selector,
            property: declaration.property,
            value: `${declaration.value} (${why})`,
            line: declaration.line,
          });
      }
    }
    return findings;
  }
  // Component: no colour literal outside comments; inline styles on tokens.
  const code = source.replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*/g, (comment) => comment.replace(/[^\n]/g, " "));
  code.split("\n").forEach((text, index) => {
    if (HEX_COLOR.test(text) || /\b(?:rgba?|hsla?|oklch|oklab)\(/i.test(text))
      findings.push({
        file: rel,
        kind: "token-only",
        selector: "",
        property: "source",
        value: `${text.trim()} (a colour literal)`,
        line: index + 1,
      });
  });
  return [...findings, ...inlineStyleFindings(rel, source)];
}

/** All token-only findings; each is an error regardless of baseline. */
export function findTokenOnlyViolations(scopedRel?: ReadonlySet<string>): Finding[] {
  const targets = scopedRel ? TOKEN_ONLY_FILES.filter((rel) => scopedRel.has(rel)) : TOKEN_ONLY_FILES;
  return targets.flatMap((rel) => {
    const path = join(SRC, rel);
    if (!existsSync(path))
      return [
        {
          file: rel,
          kind: "token-only" as const,
          selector: "",
          property: "file",
          value: "missing (TOKEN_ONLY_FILES names a file that is not there)",
          line: 0,
        },
      ];
    const source = readFileSync(path, "utf8");
    if (rel.endsWith(".css")) {
      const blocks = parse(source);
      return [...findingsForFile(path, blocks), ...tokenOnlyFindings(rel, source, blocks)];
    }
    return tokenOnlyFindings(rel, source);
  });
}

function findingsForFile(file: string, parsedBlocks?: ParsedBlock[]): Finding[] {
  const rel = relative(SRC, file);
  const tokenFile = TOKEN_FILES.has(rel.replaceAll("\\", "/"));
  const blocks = parsedBlocks ?? parse(readFileSync(file, "utf8"));
  const findings: Finding[] = [];
  for (const block of blocks) {
    if (block.selector.startsWith("@") || inReduce(block)) continue;
    for (const declaration of block.declarations) {
      if (declaration.property.startsWith("--")) continue;
      if (SPACING_PROPERTY.test(declaration.property) && isOutsideScale(declaration.property, declaration.value)) {
        findings.push({
          file: rel,
          kind: "spacing",
          selector: block.selector,
          property: declaration.property,
          value: declaration.value,
          line: declaration.line,
        });
      } else if (
        HEIGHT_PROPERTY.test(declaration.property) &&
        isOutsideScale(declaration.property, declaration.value, block.selector)
      ) {
        findings.push({
          file: rel,
          kind: "height",
          selector: block.selector,
          property: declaration.property,
          value: declaration.value,
          line: declaration.line,
        });
      } else if (!tokenFile) {
        const kind = tokenLiteralKind(declaration.property, declaration.value);
        if (kind) {
          findings.push({
            file: rel,
            kind,
            selector: block.selector,
            property: declaration.property,
            value: declaration.value,
            line: declaration.line,
          });
        }
      }
    }
  }
  return findings;
}

function glassFindings(scopedCssRel?: ReadonlySet<string>): Finding[] {
  if (scopedCssRel !== undefined && scopedCssRel.size === 0) return [];
  const blocks = glassContextRules(SRC) as Block[];
  const findings: Finding[] = [];
  for (const block of blocks) {
    if (scopedCssRel && !scopedCssRel.has(block.file.replaceAll("\\", "/"))) continue;
    if (inReduce(block as unknown as ParsedBlock)) continue;
    const named = NAMED_GLASS.test(block.selector);
    const glass =
      named ||
      targetsRequiredGlass(block.selector) ||
      /\.[\w-]*glass[\w-]*/i.test(block.selector) ||
      block.decls.some((decl) => decl.prop.endsWith("backdrop-filter"));
    if (!glass) continue;
    for (const declaration of block.decls) {
      if (declaration.allowed) continue;
      const isFill = declaration.prop === "background" || declaration.prop === "background-color";
      const isGlassToken = declaration.prop.startsWith("--") && declaration.prop.includes("glass");
      if (!isFill && !isGlassToken) continue;
      const opaque = /^\d+(?:\.\d+)?%$/.test(declaration.value)
        ? Number.parseFloat(declaration.value) >= 100
        : fillKind(declaration.value) === "opaque";
      if (opaque) {
        findings.push({
          file: block.file,
          kind: "opaque-glass",
          selector: block.selector,
          property: declaration.prop,
          value: declaration.value,
          line: declaration.line,
        });
      }
    }
  }
  return findings;
}

// Sound raw-source pre-filters so files that cannot trigger a TS/TSX rule skip TypeScript AST parsing.
// Escapes that can decode to an ASCII character (0x00–0x7F) or join tokens across a line continuation fall through
// to the AST walk; non-ASCII UI escapes like \u2026 (…) or \u2014 (—) cannot synthesize ASCII tokens and stay skipped.
const ASCII_UNICODE_ESCAPE = /\\u(?:00[0-7][0-9a-fA-F]|\{0*[0-7]?[0-9a-fA-F]\})/;
const STRING_CHAR_ESCAPE = new RegExp(
  `${ASCII_UNICODE_ESCAPE.source}|\\\\(?:x[0-7][0-9a-fA-F]|0?[1-7][0-7]|1[0-7][0-7]|\\r?\\n)`,
);
// Only `style={{ ... }}` (with optional parens/comments between `=` / `{` and the object literal `{`) matches.
const INLINE_STYLE_HINT = new RegExp(
  `\\bstyle\\s*(?:(?:\\/\\/[^\\n]*\\n|\\/\\*[\\s\\S]*?\\*\\/)\\s*)*=\\s*\\{(?:\\s|\\(|\\/\\/[^\\n]*\\n|\\/\\*[\\s\\S]*?\\*\\/)*\\{|${ASCII_UNICODE_ESCAPE.source}`,
);
const QUOTED_PX_MS = /["'`]\s*(?:\\[ntr]\s*)*(-?(?:\d+\.?\d*|\.\d+)(?:px|ms))\s*(?:\\[ntr]\s*)*["'`]/gi;
const RAW_MOTION_TIME = /(?<![\d.])(\d+(?:\.\d+)?|\.\d+) ?(ms|s)\b/g;
const SCRIPT_MOTION_NUM_NAME_HINT = /(?:MS|[a-z]Ms|\bms|[Dd]uration|DURATION)\b/;
const NON_PLAIN_NUMERIC =
  /(?:\b0[xXbBoO][0-9a-fA-F]+(?:_[0-9a-fA-F]+)*|(?:\b\d+(?:_\d+)*(?:\.(?:\d+(?:_\d+)*)?)?|(?<!\d)\.\d+(?:_\d+)*)[eE][+-]?\d+(?:_\d+)*|\b\d+(?:_\d+)+(?![eE]))/g;

let tokenValueSetCache: Set<string> | undefined;
function designTokenValueSet(): Set<string> {
  tokenValueSetCache ??= new Set(designTokens().map((token) => token.value));
  return tokenValueSetCache;
}

function mayHaveInlineStyle(source: string): boolean {
  return INLINE_STYLE_HINT.test(source);
}

function mayHaveTsTokenCopy(source: string): boolean {
  if (STRING_CHAR_ESCAPE.test(source)) return true;
  const known = designTokenValueSet();
  QUOTED_PX_MS.lastIndex = 0;
  for (let match = QUOTED_PX_MS.exec(source); match; match = QUOTED_PX_MS.exec(source)) {
    const normalized = normalizePxMs(match[1]!);
    if (normalized && known.has(normalized)) return true;
  }
  return false;
}

let scaleDecimalNumberCache: RegExp | undefined;
function scaleDecimalNumber(): RegExp {
  scaleDecimalNumberCache ??= new RegExp(
    `(?<!\\d)0*(?:${[...SCALE.ms].map((value) => String(value).replace(".", "\\.")).join("|")})(?!\\d)`,
  );
  return scaleDecimalNumberCache;
}

function mayHaveScriptMotion(source: string): boolean {
  if (STRING_CHAR_ESCAPE.test(source)) return true;
  if (source.includes("cubic-bezier(")) return true;
  RAW_MOTION_TIME.lastIndex = 0;
  for (let match = RAW_MOTION_TIME.exec(source); match; match = RAW_MOTION_TIME.exec(source)) {
    const ms = Number(match[1]) * (match[2] === "s" ? 1000 : 1);
    if (SCALE.ms.has(Math.round(ms * 1000) / 1000)) return true;
  }
  if (SCRIPT_MOTION_NUM_NAME_HINT.test(source)) {
    if (scaleDecimalNumber().test(source)) return true;
    NON_PLAIN_NUMERIC.lastIndex = 0;
    for (let match = NON_PLAIN_NUMERIC.exec(source); match; match = NON_PLAIN_NUMERIC.exec(source)) {
      if (SCALE.ms.has(Number(match[0].replaceAll("_", "")))) return true;
    }
  }
  return false;
}

/** React appends px to bare numbers on these properties. */
const PX_NUMBER_PROPERTY =
  /^(?:padding|margin|gap|row-gap|column-gap|inset|top|right|bottom|left|border(?:-[a-z]+)*-radius|height|min-height)(?:-[a-z-]+)?$/;

function kebab(name: string): string {
  return name.replace(/[A-Z]/g, (letter) => `-${letter.toLowerCase()}`);
}

/** Strip syntax-only wrappers around a style expression. */
function unwrapExpression(node: OxcNode): OxcNode {
  let cur = unwrapChain(node) ?? node;
  while (
    cur.type === "ParenthesizedExpression" ||
    cur.type === "TSAsExpression" ||
    cur.type === "TSSatisfiesExpression"
  ) {
    cur = unwrapChain(cur.expression as OxcNode) ?? (cur.expression as OxcNode);
  }
  return cur;
}

function propKeyName(prop: OxcNode): string | undefined {
  if (prop.computed) return undefined;
  const key = prop.key as OxcNode | undefined;
  if (!key) return undefined;
  if (key.type === "Identifier") return key.name as string;
  if (isStringLiteral(key)) return key.value as string;
  return undefined;
}

/** Literal values of an inline style property: string, number, or either branch of ?: / ?? / ||. */
function styleValues(rawNode: OxcNode, property: string): string[] {
  const node = unwrapExpression(rawNode);
  const str = stringLikeText(node);
  if (str !== undefined) return [str];
  if (node.type === "TemplateLiteral") {
    const quasis = node.quasis as Array<{ value?: { cooked?: string | null; raw?: string } }>;
    if (quasis.length > 0) {
      const head = quasis[0]!.value?.cooked ?? quasis[0]!.value?.raw ?? "";
      return [
        head +
          quasis
            .slice(1)
            .map((q) => `var(--expr)${q.value?.cooked ?? q.value?.raw ?? ""}`)
            .join(""),
      ];
    }
  }
  if (isNumericLiteral(node)) {
    const num = node.value as number;
    const text = String(num);
    return [PX_NUMBER_PROPERTY.test(property) && num !== 0 ? `${text}px` : text];
  }
  if (
    node.type === "UnaryExpression" &&
    node.operator === "-" &&
    node.prefix === true &&
    isNumericLiteral(node.argument as OxcNode | undefined)
  ) {
    return styleValues(node.argument as OxcNode, property).map((value) => `-${value}`);
  }
  if (node.type === "ConditionalExpression") {
    return [...styleValues(node.consequent as OxcNode, property), ...styleValues(node.alternate as OxcNode, property)];
  }
  if (node.type === "LogicalExpression" && (node.operator === "??" || node.operator === "||")) {
    return styleValues(node.right as OxcNode, property);
  }
  return [];
}

/** Literal design values in TSX inline `style={{ ... }}`, judged like the CSS declaration. */
export function inlineStyleFindings(rel: string, source: string, sharedAst?: ParsedOxcFile): Finding[] {
  if (!mayHaveInlineStyle(source)) return [];
  const ast = sharedAst ?? parseOxc(rel, source, "tsx");
  const findings: Finding[] = [];
  walkOxcStack(ast.program as unknown as OxcNode, (node) => {
    if (
      node.type !== "JSXAttribute" ||
      (node.name as OxcNode | undefined)?.type !== "JSXIdentifier" ||
      (node.name as OxcNode).name !== "style"
    ) {
      return;
    }
    const init = node.value as OxcNode | null | undefined;
    if (!init || init.type !== "JSXExpressionContainer") return;
    const expr = init.expression as OxcNode | undefined;
    if (!expr || expr.type === "JSXEmptyExpression") return;
    const styleObject = unwrapExpression(expr);
    if (styleObject.type !== "ObjectExpression") return;
    for (const prop of styleObject.properties as OxcNode[]) {
      if (prop.type !== "Property" || prop.kind !== "init" || prop.shorthand || prop.method) continue;
      const name = propKeyName(prop);
      if (!name || name.startsWith("--")) continue;
      const property = kebab(name);
      const line = lineNumberAt(ast, prop.start);
      for (const value of styleValues(prop.value as OxcNode, property)) {
        const kind =
          SPACING_PROPERTY.test(property) && isOutsideScale(property, value)
            ? "spacing"
            : HEIGHT_PROPERTY.test(property)
              ? undefined
              : tokenLiteralKind(property, value);
        if (kind) findings.push({ file: rel, kind, selector: "style={{}}", property, value, line });
      }
    }
  });
  return findings;
}

/*
 * Token copies (`token-copy`): a px/ms literal equal to a value one named token holds, in a test,
 * gallery or stylesheet. The number then lives twice and a token change leaves the copy behind
 * (cmux#43627 moved one line height through 11 files). Tokens come from design-token-values.ts: plain
 * px/ms `:root` custom properties, global or of the file's surface, matched within one family (radius,
 * duration, spacing, size, stroke) and only when exactly one token holds the value, so `line-height: 18px`
 * never maps to an 18px radius and an 8px shared by four tokens is no finding.
 *
 * Where a literal counts:
 *   CSS (every sheet, galleries too): a declaration's px/ms outside var() and calc(), judged by property
 *     (`gap: 2px` is --grid-half-step's; custom property definitions are tokens).
 *   tests and galleries (`*.test.*`, `*.gallery.*` under src/ and test/): a "Npx"/"Nms" string as an
 *     expect() or matcher argument, a ===/!== operand, or an inline `style={{}}` value. The property
 *     comes from the style key, the object key, or the last CSS property named in the expect() subject /
 *     other operand (`style.gap`, `.get("gap")`, `getPropertyValue("gap")`); with no hint only a duration counts.
 *
 * Finding: `token copy: <file>:<line> <context> "<value>" is <token> (<sheet>)`. Use var(<token>) in CSS
 * or style objects; in tests use designTokenValue from test/support/gridTokens.ts (bun) or
 * getComputedStyle(...).getPropertyValue("<token>") (browser). A literal that merely equals a token
 * (fixture size, unrelated 40px) stays in the baseline, which only shrinks.
 */
const LITERAL_PX_MS = /(?<![\w.#-])(-?(?:\d+\.?\d*|\.\d+))(px|ms)\b/gi;
const STROKE_SHORTHAND = /^(?:outline|border(?:-(?:top|right|bottom|left|block|inline))?)$/;

/** `value` without var() and calc() calls, so fallbacks and arithmetic are not copies. */
function withoutVarsOrCalc(value: string): string {
  return withoutVars(value).replace(/calc\((?:[^()]|\([^()]*\))*\)/gi, "§");
}

function onScale(family: TokenFamily, value: string, icon: boolean): boolean {
  if (!value.endsWith("px")) return false;
  const size = Math.abs(Number.parseFloat(value));
  if (family === "spacing") return LAYOUT_SPACING.has(size);
  if (family === "radius") return RADIUS.has(size);
  if (family === "size") return (icon ? ICON_HEIGHT : CONTROL_HEIGHT).has(size);
  return false;
}

function cssTokenCopies(file: string, parsedBlocks?: ParsedBlock[]): Finding[] {
  const rel = relative(SRC, file).replaceAll("\\", "/");
  const findings: Finding[] = [];
  for (const block of parsedBlocks ?? parse(readFileSync(file, "utf8"))) {
    if (block.selector.startsWith("@") || /^(?:from|to|\d+(?:\.\d+)?%)/.test(block.selector)) continue;
    const icon = isIconSelector(block.selector);
    for (const declaration of block.declarations) {
      if (declaration.property.startsWith("--")) continue;
      const family = STROKE_SHORTHAND.test(declaration.property) ? "stroke" : propertyFamily(declaration.property);
      if (!family) continue;
      for (const match of withoutVarsOrCalc(declaration.value).matchAll(LITERAL_PX_MS)) {
        const value = normalizePxMs(match[0]);
        const literalFamily = value?.endsWith("ms") ? "duration" : family;
        if (!value || (literalFamily === "duration") !== (family === "duration")) continue;
        // A literal on the adopted scale is allowed (design/grid.md; owned by the ratchet above); only off-scale values a token names are copies.
        if (onScale(literalFamily, value, icon)) continue;
        const token = tokenFor(rel, value, literalFamily, block.selector, icon);
        if (token)
          findings.push({
            file: rel,
            kind: "token-copy",
            selector: block.selector,
            property: declaration.property,
            value,
            line: declaration.line,
            token: token.name,
            sheet: token.sheet,
          });
      }
    }
  }
  return findings;
}

const KNOWN_PROPERTY =
  /^(?:border(?:-[a-z]+)*-radius|transition(?:-duration|-delay)?|animation(?:-duration|-delay)?|padding(?:-[a-z-]+)?|margin(?:-[a-z-]+)?|inset(?:-[a-z-]+)?|(?:row-|column-)?gap|top|right|bottom|left|(?:min-|max-)?(?:width|height)|block-size|inline-size|flex-basis|outline(?:-width)?|border(?:-[a-z]+)?-width)$/;

/** The last CSS property named in code (`style.borderRadius`, `.get("gap")`, `"min-height"`). */
function propertyHint(text: string): string | undefined {
  let hint: string | undefined;
  for (const match of text.matchAll(/[A-Za-z][\w-]*/g)) {
    const property = kebab(match[0]);
    if (KNOWN_PROPERTY.test(property)) hint = property;
  }
  return hint;
}

function testAndGalleryFiles(): string[] {
  const walk = (dir: string): string[] =>
    readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
      if (entry.isDirectory() && (entry.name === "node_modules" || entry.name === "generated")) return [];
      const path = join(dir, entry.name);
      if (entry.isDirectory()) return walk(path);
      return /\.(?:test|gallery)\.tsx?$/.test(entry.name) || /\.gallery\.[\w.]*tsx?$/.test(entry.name) ? [path] : [];
    });
  return [...walk(SRC), ...walk(join(ROOT, "test"))];
}

function isExpectCall(node: OxcNode | undefined): boolean {
  if (!node || node.type !== "CallExpression") return false;
  const callee = unwrapChain(node.callee as OxcNode | undefined);
  return Boolean(callee && callee.type === "Identifier" && callee.name === "expect");
}

/** The expect(...) call at the root of a matcher chain (`expect(x).not.toBe`), if `call` is one. */
function expectRoot(call: OxcNode): OxcNode | undefined {
  let node = unwrapChain(call.callee as OxcNode | undefined);
  while (node && (node.type === "MemberExpression" || node.type === "CallExpression")) {
    if (isExpectCall(node)) return node;
    node =
      node.type === "MemberExpression"
        ? unwrapChain(node.object as OxcNode | undefined)
        : unwrapChain(node.callee as OxcNode | undefined);
  }
  return undefined;
}

const COMPARISON = new Set(["===", "!==", "==", "!="]);

function isStatementNode(node: OxcNode): boolean {
  const { type } = node;
  if (type === "VariableDeclarator") return false;
  return type.endsWith("Statement") || type.endsWith("Declaration");
}

/** Token copies in one test or gallery source (`rel` is under src/, `../test/...` for webviews/test). */
export function tsTokenCopies(rel: string, source: string, sharedAst?: ParsedOxcFile): Finding[] {
  if (!mayHaveTsTokenCopy(source)) return [];
  const ast = sharedAst ?? parseOxc(rel, source, "tsx");
  const findings: Finding[] = [];
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    const raw = stringLikeText(node);
    if (raw === undefined) return;
    const value = normalizePxMs(raw);
    if (!value) return;
    let context: string | undefined;
    let hint: string | undefined;
    let outer: OxcNode = node;
    let pi = ancestors.length - 1;
    while (pi >= 0) {
      const p = ancestors[pi]!;
      if (
        p.type === "ParenthesizedExpression" ||
        p.type === "TSAsExpression" ||
        p.type === "ConditionalExpression" ||
        p.type === "ChainExpression"
      ) {
        outer = p;
        pi--;
        continue;
      }
      break;
    }
    const parent = pi >= 0 ? ancestors[pi] : undefined;
    const key =
      parent &&
      parent.type === "Property" &&
      parent.kind === "init" &&
      !parent.shorthand &&
      !parent.method &&
      parent.value === outer
        ? propKeyName(parent)
        : undefined;
    if (key !== undefined) {
      if (key.startsWith("--")) {
        // A custom property set to a value is a token definition, not a copy.
      } else {
        // A style object: `style={{ gap: "2px" }}` or one an assertion compares.
        const objIdx = pi - 1;
        const object = objIdx >= 0 ? ancestors[objIdx] : undefined;
        const exprContainer = objIdx >= 1 ? ancestors[objIdx - 1] : undefined;
        const jsxAttr = objIdx >= 2 ? ancestors[objIdx - 2] : undefined;
        const styleAttr = Boolean(
          object?.type === "ObjectExpression" &&
          exprContainer?.type === "JSXExpressionContainer" &&
          jsxAttr?.type === "JSXAttribute" &&
          (jsxAttr.name as OxcNode | undefined)?.type === "JSXIdentifier" &&
          (jsxAttr.name as OxcNode).name === "style",
        );
        let k = objIdx;
        while (k > 0 && ancestors[k]!.type !== "CallExpression" && !isStatementNode(ancestors[k]!)) k--;
        const enclosing = k >= 0 ? ancestors[k] : undefined;
        const asserted = Boolean(
          enclosing && enclosing.type === "CallExpression" && (isExpectCall(enclosing) || expectRoot(enclosing)),
        );
        if (styleAttr || asserted) {
          context = styleAttr ? "style" : "expect";
          hint = kebab(key);
        }
      }
    } else if (parent?.type === "CallExpression" && (parent.arguments as OxcNode[]).includes(outer)) {
      const root = isExpectCall(parent) ? parent : expectRoot(parent);
      if (root) {
        context = "expect";
        hint = propertyHint((root.arguments as OxcNode[]).map((arg) => source.slice(arg.start, arg.end)).join(" "));
      }
    } else if (parent?.type === "BinaryExpression" && COMPARISON.has(parent.operator as string)) {
      context = "compare";
      const other = (unwrapChain(parent.left as OxcNode) === outer ? parent.right : parent.left) as OxcNode;
      hint = propertyHint(source.slice(other.start, other.end));
    }
    if (context && parent) {
      // In tests left/top/right/bottom is usually a computed position, not a spacing token.
      const positional = hint !== undefined && context !== "style" && /^(?:top|right|bottom|left|inset)/.test(hint);
      const family: TokenFamily | undefined = value.endsWith("ms")
        ? hint === undefined || propertyFamily(hint) === "duration"
          ? "duration"
          : undefined
        : hint === undefined || positional
          ? undefined
          : STROKE_SHORTHAND.test(hint)
            ? "stroke"
            : propertyFamily(hint);
      const around = source.slice(parent.start, parent.end).slice(0, 400);
      const icon = /icon|glyph|svg/i.test(around);
      // On-scale values are the scale's, as in CSS; only off-scale values a token names are copies.
      const sanctioned = family !== undefined && onScale(family, value, icon);
      const token = family && !sanctioned && tokenFor(rel, value, family, around, icon);
      if (token) {
        findings.push({
          file: rel,
          kind: "token-copy",
          selector: context,
          property: context,
          value,
          line: lineNumberAt(ast, node.start),
          token: token.name,
          sheet: token.sheet,
        });
      }
    }
  });
  return findings;
}

export function findTokenCopies(): Finding[] {
  return [
    ...cssFiles().flatMap((file) => cssTokenCopies(file)),
    ...testAndGalleryFiles().flatMap((file) =>
      tsTokenCopies(relative(SRC, file).replaceAll("\\", "/"), readFileSync(file, "utf8")),
    ),
  ];
}

/**
 * Motion literals in scripts (kind `motion-literal`): a TS/TSX file, tests and galleries too, hand-typing
 * a duration or curve the motion scale names, so a scale change must find every copy (cmux#39380 moved
 * 265 to 180 ms in 14 files; Leo, 2026-11-14: "fewer sources of truth for individual things"). Values come
 * from webviews/src/motion/scale.generated.ts (`MOTION_MS.standard`, `MOTION_SETTLE_MS`, `MOTION_SETTLE`,
 * `MOTION_EASE_OUT`) or `var(--cmux-motion-*)` in CSS strings. Counted:
 *   string   a string/template piece with a scale step as CSS time (80/120/180/240 ms or
 *            0.08/0.12/0.18/0.24 s, "180 ms" in prose too) or the ease-out or settle curve.
 *            A `var(--cmux-motion-*, 180ms)` fallback belongs to scripts/cmux-next/gen-motion-scale.py --check.
 *   number   a bare 80/120/180/240 bound to a ms-like name (`FOLD_MS`, `durationMs`, `duration:`) or
 *            asserted against one (`expect(fold.durationMs).toBe(180)`).
 * A line marked `motion-allow: <reason>` is a reviewed exception (e.g. a 120 ms debounce). The generated
 * scale is not scanned.
 *
 * Steps and curves come from schemas/motion-scale/motion-scale.json, so a new step is flagged and a
 * retired one dropped with no edit here (cmux#44271 review).
 */
/** The parts of motion-scale.json the detector reads. */
export type MotionScaleSource = {
  steps: { ms: number }[];
  easeOut: number[];
  settle: { ms: number; bezier: number[] };
  send: { ms: number; ease: number[] };
};
const MOTION_SCALE_JSON = join(ROOT, "..", "schemas", "motion-scale", "motion-scale.json");
/** What a hand-typed copy of `scale` looks like: durations (ms) and curves. */
export type MotionScaleMatchers = { ms: Set<number>; curve: RegExp };
export function motionScaleMatchers(scale: MotionScaleSource): MotionScaleMatchers {
  // A 0 ms send is "no motion", not a step anyone copies.
  const ms = new Set(
    [...scale.steps.map((step) => step.ms), scale.settle.ms, scale.send.ms].filter((value) => value > 0),
  );
  const curves = [scale.easeOut, scale.settle.bezier, scale.send.ease];
  const points = (curve: number[]) => curve.map((point) => String(point).replace(".", "\\.")).join("\\s*,\\s*");
  return { ms, curve: new RegExp(`cubic-bezier\\(\\s*(?:${[...new Set(curves.map(points))].join("|")})\\s*\\)`, "g") };
}
const SCALE = motionScaleMatchers(JSON.parse(readFileSync(MOTION_SCALE_JSON, "utf8")) as MotionScaleSource);
const MOTION_TIME = /(?<![\w.$-])(\d+(?:\.\d+)?|\.\d+) ?(ms|s)\b/g;
const SCALE_FALLBACK = /var\(\s*--cmux-(?:motion|ease|spinner)-[\w-]+\s*,(?:[^()]|\([^()]*\))*\)/g;
const MS_NAME = /(?:^|_)MS$|[a-z]Ms$|^ms$|[Dd]uration$|DURATION$/;
const MOTION_ALLOW = /motion(?::\s*allow|-allow:)\s*\S/;
/** Generated scales (motion/scale.generated.ts, ui/designTokens.generated.ts) are the source. */
const SCRIPT_SKIP = /\.generated\.ts$|\.d\.ts$/;

/** Scale-named durations and curves typed in `text` (a string's contents). */
export function motionLiteralsInText(text: string, scale: MotionScaleMatchers = SCALE): string[] {
  const bare = text.replace(SCALE_FALLBACK, "§");
  const found: string[] = [];
  for (const match of bare.matchAll(MOTION_TIME)) {
    const ms = Number(match[1]) * (match[2]!.toLowerCase() === "s" ? 1000 : 1);
    if (scale.ms.has(Math.round(ms * 1000) / 1000)) found.push(match[0]);
  }
  for (const match of bare.matchAll(scale.curve)) found.push(match[0].replace(/\s+/g, " "));
  return found;
}

function isFunctionLikeNode(node: OxcNode | undefined): boolean {
  return Boolean(
    node &&
    (node.type === "FunctionDeclaration" ||
      node.type === "FunctionExpression" ||
      node.type === "ArrowFunctionExpression"),
  );
}

function bindingName(node: OxcNode, ancestors: readonly OxcNode[]): string | undefined {
  const pi = logicalAncestorIndex(ancestors);
  const parent = pi >= 0 ? ancestors[pi] : undefined;
  if (!parent) return undefined;
  const name = (n: OxcNode | null | undefined): string | undefined => {
    if (!n) return undefined;
    if (n.type === "Identifier") return n.name as string;
    if (isStringLiteral(n)) return n.value as string;
    if (n.type === "PrivateIdentifier") return `#${n.name as string}`;
    return undefined;
  };
  if (parent.type === "VariableDeclarator" && parent.init === node) return name(parent.id as OxcNode);
  if (
    parent.type === "Property" &&
    parent.kind === "init" &&
    !parent.shorthand &&
    !parent.method &&
    !parent.computed &&
    parent.value === node
  ) {
    return name(parent.key as OxcNode);
  }
  if (parent.type === "PropertyDefinition" && !parent.computed && parent.value === node) {
    return name(parent.key as OxcNode);
  }
  if (parent.type === "AssignmentPattern" && parent.right === node) {
    const owner = pi > 0 ? ancestors[pi - 1] : undefined;
    if (
      (owner?.type === "TSParameterProperty" && owner.parameter === parent) ||
      (isFunctionLikeNode(owner) && (owner!.params as OxcNode[]).includes(parent))
    ) {
      return name(parent.left as OxcNode);
    }
  }
  if (
    parent.type === "AssignmentExpression" &&
    parent.operator === "=" &&
    unwrapChain(parent.right as OxcNode) === node
  ) {
    const left = unwrapChain(parent.left as OxcNode);
    if (left?.type === "MemberExpression" && !left.computed) {
      const prop = left.property as OxcNode | undefined;
      if (prop?.type === "Identifier" || prop?.type === "PrivateIdentifier") {
        return name(prop);
      }
    }
    return name(left);
  }
  // expect(<subject>).toBe(180): the subject names it.
  if (parent.type === "CallExpression") {
    const callee = unwrapChain(parent.callee as OxcNode | undefined);
    if (
      callee?.type === "MemberExpression" &&
      !callee.computed &&
      (callee.property as OxcNode | undefined)?.type === "Identifier"
    ) {
      const matcher = (callee.property as OxcNode).name as string;
      const target = unwrapChain(callee.object as OxcNode | undefined);
      if (
        /^to(?:Be|Equal|BeCloseTo|BeLessThanOrEqual|BeGreaterThanOrEqual)$/.test(matcher) &&
        target?.type === "CallExpression"
      ) {
        const subject = unwrapChain((target.arguments as OxcNode[])[0]);
        const targetCallee = unwrapChain(target.callee as OxcNode | undefined);
        if (subject && targetCallee?.type === "Identifier" && targetCallee.name === "expect") {
          const subjProp =
            subject.type === "MemberExpression" && !subject.computed
              ? (subject.property as OxcNode | undefined)
              : undefined;
          const last =
            subjProp?.type === "Identifier" || subjProp?.type === "PrivateIdentifier"
              ? (name(subjProp) ?? "")
              : subject.type === "Identifier"
                ? (subject.name as string)
                : "";
          return last || undefined;
        }
      }
    }
  }
  return undefined;
}

/** Hand-typed motion-scale literals in one script (see header above `motionScaleMatchers`). */
export function scriptMotionFindings(rel: string, source: string, sharedAst?: ParsedOxcFile): Finding[] {
  if (!mayHaveScriptMotion(source)) return [];
  const ast = sharedAst ?? parseOxc(rel, source, rel.endsWith("x") ? "tsx" : "ts");
  let lines: string[] | undefined;
  const findings: Finding[] = [];
  const push = (offset: number, property: "string" | "number", value: string) => {
    const line = lineNumberAt(ast, offset);
    lines ??= source.split("\n");
    if (MOTION_ALLOW.test(lines[line - 1] ?? "") || MOTION_ALLOW.test(lines[line - 2] ?? "")) return;
    findings.push({ file: rel, kind: "motion-literal", selector: "", property, value, line });
  };
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    if (isStringLiteral(node)) {
      for (const value of motionLiteralsInText(node.value as string)) push(node.start, "string", value);
    } else if (node.type === "TemplateElement") {
      const val = node.value as { cooked?: string | null; raw?: string } | undefined;
      const text = val?.cooked ?? val?.raw ?? "";
      for (const value of motionLiteralsInText(text)) push(node.start, "string", value);
    } else if (node.type === "JSXText") {
      const offset = jsxTextStart(node, source);
      for (const value of motionLiteralsInText(node.value as string)) push(offset, "string", value);
    } else if (isNumericLiteral(node) && SCALE.ms.has(node.value as number)) {
      const name = bindingName(node, ancestors);
      if (name && MS_NAME.test(name)) push(node.start, "number", String(node.value));
    }
  });
  return findings;
}

function normalizeChangedPath(raw: string): string {
  return raw
    .trim()
    .replaceAll("\\", "/")
    .replace(/^(?:\.\/)+/, "");
}

function isExistingFile(candidate: string): boolean {
  try {
    return existsSync(candidate) && statSync(candidate).isFile();
  } catch {
    return false;
  }
}

function resolveScopedFile(raw: string): string | undefined {
  const norm = normalizeChangedPath(raw);
  if (!norm) return undefined;
  const candidates = norm.startsWith("webviews/")
    ? [resolve(ROOT, norm.slice("webviews/".length)), resolve(ROOT, "..", norm), resolve(process.cwd(), norm)]
    : [resolve(ROOT, norm), resolve(SRC, norm), resolve(process.cwd(), norm), resolve(ROOT, "..", norm)];
  for (const candidate of candidates) {
    if (isExistingFile(candidate)) return candidate;
  }
  return undefined;
}

const GLOBAL_CHANGED_INPUTS = new Set([
  "schemas/motion-scale/motion-scale.json",
  "webviews/package.json",
  "webviews/bun.lock",
  "webviews/scripts/check-design-tokens.ts",
  "webviews/scripts/design-token-values.ts",
  "webviews/scripts/design-tokens-baseline.jsonl",
  "webviews/scripts/check-glass-never-opaque.ts",
  "webviews/scripts/check-icon-scale.ts",
  "webviews/scripts/oxcAst.ts",
  "webviews/scripts/ratchet-shrink.mjs",
  ...GLOBAL_TOKEN_SHEETS.map((sheet) => `webviews/src/${sheet}`),
]);

/**
 * Under the fast gates (`CMUX_WEB_LINT_CHANGED_FILES`, matching `check-stable-ref-reads.mjs`),
 * scope PR checks to the changed files so untouched base-red sheets do not trigger false failures
 * or a full base re-run. Falls back to full scan (`undefined`) if:
 * - the list file is missing, a directory, or unreadable;
 * - any checker, baseline, package/lockfile, schema, or global token sheet changed;
 * - any file under `webviews/src/` or `webviews/test/` was deleted/renamed away (preserves
 *   baseline shrink checks, `TOKEN_ONLY_FILES` checks, and deleted CSS sheets);
 * - any `.css` file under `webviews/` changed (adding, editing, or removing a `--*:` custom
 *   property can affect cross-sheet token-copy and glass resolution).
 */
export function changedFilesFromEnv(listPath: string | undefined): string[] | undefined {
  if (!listPath) return undefined;
  let rawText: string;
  try {
    rawText = readFileSync(listPath, "utf8");
  } catch {
    return undefined;
  }
  const repoPaths = rawText.split("\n").map(normalizeChangedPath).filter(Boolean);
  if (repoPaths.some((file) => GLOBAL_CHANGED_INPUTS.has(file))) return undefined;
  const resolved: string[] = [];
  const seen = new Set<string>();
  for (const rel of repoPaths) {
    if (!rel.startsWith("webviews/")) continue;
    const subRel = rel.slice("webviews/".length);
    const abs = resolve(ROOT, subRel);
    if (!isInDir(abs, ROOT)) return undefined;
    // Any changed CSS sheet can add, edit, or remove custom properties or glass context rules.
    if (rel.endsWith(".css")) return undefined;
    const isCheckedTree = rel.startsWith("webviews/src/") || rel.startsWith("webviews/test/");
    if (!isExistingFile(abs)) {
      // A deleted or renamed-away file in src/ or test/ must run a full scan for baseline shrink & token-only checks.
      if (isCheckedTree) return undefined;
      continue;
    }
    if (!isCheckedTree || seen.has(abs)) continue;
    seen.add(abs);
    resolved.push(abs);
  }
  return resolved;
}

/** Resolve effective scoped files for CLI flags + env var (`--fix` and `--update-baseline` always ignore the env var). */
export function resolveScopedFilesForCli(
  cliArgs: readonly string[],
  envListPath: string | undefined,
): { explicitScoped: string[] | undefined; scopedFiles: string[] | undefined; updateBaseline: boolean; fix: boolean } {
  const fix = cliArgs.includes("--fix");
  const updateBaseline = cliArgs.includes("--update-baseline");
  const explicitScoped = parseScopedFiles(cliArgs);
  const scopedFiles = fix || updateBaseline ? undefined : (explicitScoped ?? changedFilesFromEnv(envListPath));
  return { explicitScoped, scopedFiles, updateBaseline, fix };
}

/** Parse `--files <path...>` or `--files=a,b` from CLI args; returns undefined when not in scoped mode. */
export function parseScopedFiles(argv: readonly string[]): string[] | undefined {
  const raw: string[] = [];
  let sawFlag = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--files") {
      sawFlag = true;
      for (let j = i + 1; j < argv.length && !argv[j]!.startsWith("--"); j++) {
        raw.push(argv[j]!);
        i = j;
      }
    } else if (arg.startsWith("--files=")) {
      sawFlag = true;
      for (const part of arg.slice("--files=".length).split(",")) {
        if (part.trim()) raw.push(part.trim());
      }
    }
  }
  if (!sawFlag) return undefined;
  const resolved: string[] = [];
  const seen = new Set<string>();
  for (const item of raw) {
    const path = resolveScopedFile(item);
    if (path && !seen.has(path)) {
      seen.add(path);
      resolved.push(path);
    }
  }
  return resolved;
}

/** Subset a full baseline map to rows whose file path is in `scopedRelPaths`. */
export function filterBaselineForFiles(
  baseline: Map<string, number>,
  scopedRelPaths: ReadonlySet<string>,
): Map<string, number> {
  const out = new Map<string, number>();
  for (const [id, count] of baseline) {
    const file = id.split("\t", 1)[0]!.replaceAll("\\", "/");
    if (scopedRelPaths.has(file)) out.set(id, count);
  }
  return out;
}

function isInDir(file: string, dir: string): boolean {
  const rel = relative(dir, file);
  return rel !== "" && !rel.startsWith("..") && !rel.startsWith("/") && !rel.startsWith("\\");
}

function collectDesignTokenFiles(scopedFiles?: readonly string[]): {
  css: string[];
  tsx: string[];
  testAndGallery: string[];
  script: string[];
} {
  const css: string[] = [];
  const tsx: string[] = [];
  const testAndGallery: string[] = [];
  const script: string[] = [];
  const collectCss = CSS_ROOTS.length === 1 && CSS_ROOTS[0] === ".";
  const testDir = join(ROOT, "test");
  if (scopedFiles !== undefined) {
    for (const path of scopedFiles) {
      const inSrc = isInDir(path, SRC);
      const inTest = !inSrc && isInDir(path, testDir);
      if (!inSrc && !inTest) continue;
      const relParts = relative(inSrc ? SRC : testDir, path)
        .replaceAll("\\", "/")
        .split("/");
      if (relParts.includes("node_modules") || relParts.includes("generated")) continue;
      const name = basename(path);
      if (inSrc && collectCss && name.endsWith(".css")) css.push(path);
      if (inSrc && name.endsWith(".tsx") && !name.includes(".test.")) tsx.push(path);
      if (/\.(?:test|gallery)\.tsx?$/.test(name) || /\.gallery\.[\w.]*tsx?$/.test(name)) {
        testAndGallery.push(path);
      }
      if (/\.tsx?$/.test(name) && !SCRIPT_SKIP.test(path.replaceAll("\\", "/"))) {
        script.push(path);
      }
    }
    return { css, tsx, testAndGallery, script };
  }
  const walkDir = (dir: string, inSrc: boolean) => {
    if (!existsSync(dir)) return;
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.isDirectory() && (entry.name === "node_modules" || entry.name === "generated")) continue;
      const path = join(dir, entry.name);
      if (entry.isDirectory()) {
        walkDir(path, inSrc);
        continue;
      }
      if (inSrc && collectCss && entry.name.endsWith(".css")) css.push(path);
      if (inSrc && entry.name.endsWith(".tsx") && !entry.name.includes(".test.")) tsx.push(path);
      if (/\.(?:test|gallery)\.tsx?$/.test(entry.name) || /\.gallery\.[\w.]*tsx?$/.test(entry.name)) {
        testAndGallery.push(path);
      }
      if (/\.tsx?$/.test(entry.name) && !SCRIPT_SKIP.test(path.replaceAll("\\", "/"))) {
        script.push(path);
      }
    }
  };
  walkDir(SRC, true);
  if (!collectCss) css.push(...cssFiles());
  else for (const name of ROOT_FILES) css.push(join(SRC, name));
  walkDir(testDir, false);
  return { css, tsx, testAndGallery, script };
}

export function findDesignTokenViolations(): Finding[] {
  const { css, tsx, testAndGallery, script } = collectDesignTokenFiles();
  const sourceCache = new Map<string, string>();
  const readSource = (file: string): string => {
    let text = sourceCache.get(file);
    if (text === undefined) {
      text = readFileSync(file, "utf8");
      sourceCache.set(file, text);
    }
    return text;
  };
  const cssBlocksCache = new Map<string, ParsedBlock[]>();
  const parseCss = (file: string): ParsedBlock[] => {
    let blocks = cssBlocksCache.get(file);
    if (blocks === undefined) {
      blocks = parse(readSource(file));
      cssBlocksCache.set(file, blocks);
    }
    return blocks;
  };
  // Share Oxc ASTs (keyed by lang + path) across passes when the same file needs >= 2 AST scans.
  const oxcAstCache = new Map<string, ParsedOxcFile>();
  const scriptSet = new Set(script);
  const testAndGallerySet = new Set(testAndGallery);

  const cssRatchet = css.flatMap((file) => findingsForFile(file, parseCss(file)));
  const glass = glassFindings();
  const tsxInline = tsx.flatMap((file) => {
    const source = readSource(file);
    if (!mayHaveInlineStyle(source)) return [];
    const rel = relative(SRC, file);
    const willReuse =
      (testAndGallerySet.has(file) && mayHaveTsTokenCopy(source)) ||
      (scriptSet.has(file) && mayHaveScriptMotion(source));
    if (willReuse) {
      const ast = parseOxc(rel, source, "tsx");
      oxcAstCache.set(`tsx\0${file}`, ast);
      return inlineStyleFindings(rel, source, ast);
    }
    return inlineStyleFindings(rel, source);
  });
  const cssCopies = css.flatMap((file) => cssTokenCopies(file, parseCss(file)));
  const tsCopies = testAndGallery.flatMap((file) => {
    const source = readSource(file);
    if (!mayHaveTsTokenCopy(source)) return [];
    const rel = relative(SRC, file).replaceAll("\\", "/");
    const cacheKey = `tsx\0${file}`;
    let ast = oxcAstCache.get(cacheKey);
    if (!ast) {
      ast = parseOxc(rel, source, "tsx");
      if (file.endsWith(".tsx") && scriptSet.has(file) && mayHaveScriptMotion(source)) {
        oxcAstCache.set(cacheKey, ast);
      }
    }
    return tsTokenCopies(rel, source, ast);
  });
  const scriptMotion = script.flatMap((file) => {
    const source = readSource(file);
    if (!mayHaveScriptMotion(source)) return [];
    const rel = relative(SRC, file).replaceAll("\\", "/");
    const lang = rel.endsWith("x") ? "tsx" : "ts";
    const ast = oxcAstCache.get(`${lang}\0${file}`);
    return scriptMotionFindings(rel, source, ast);
  });

  return [...cssRatchet, ...glass, ...tsxInline, ...cssCopies, ...tsCopies, ...scriptMotion];
}

interface TsFileTask {
  file: string;
  tsxIndex: number;
  tgIndex: number;
  scriptIndex: number;
}

interface TsBatchResult {
  tsxInline: Array<[number, Finding[]]>;
  tsCopies: Array<[number, Finding[]]>;
  scriptMotion: Array<[number, Finding[]]>;
}

const DESIGN_TOKENS_WORKER_TAG = "check-design-tokens";

function scanDesignTokensTsBatch(batch: readonly IndexedItem<TsFileTask>[]): TsBatchResult {
  const tsxInline: Array<[number, Finding[]]> = [];
  const tsCopies: Array<[number, Finding[]]> = [];
  const scriptMotion: Array<[number, Finding[]]> = [];
  for (const { item: task } of batch) {
    const source = readFileSync(task.file, "utf8");
    const needInline = task.tsxIndex >= 0 && mayHaveInlineStyle(source);
    const needCopies = task.tgIndex >= 0 && mayHaveTsTokenCopy(source);
    const needMotion = task.scriptIndex >= 0 && mayHaveScriptMotion(source);
    if (!needInline && !needCopies && !needMotion) continue;

    const relRaw = relative(SRC, task.file);
    const relNorm = relRaw.replaceAll("\\", "/");
    const isTsx = task.file.endsWith(".tsx");
    let tsxAst: ParsedOxcFile | undefined;

    if (needInline) {
      const willReuseTsx = needCopies || (isTsx && needMotion);
      if (willReuseTsx) {
        tsxAst = parseOxc(relRaw, source, "tsx");
      }
      const found = inlineStyleFindings(relRaw, source, tsxAst);
      if (found.length) tsxInline.push([task.tsxIndex, found]);
    }
    if (needCopies) {
      if (!tsxAst) {
        tsxAst = parseOxc(relNorm, source, "tsx");
      }
      const found = tsTokenCopies(relNorm, source, tsxAst);
      if (found.length) tsCopies.push([task.tgIndex, found]);
    }
    if (needMotion) {
      const ast = isTsx ? tsxAst : undefined;
      const found = scriptMotionFindings(relNorm, source, ast);
      if (found.length) scriptMotion.push([task.scriptIndex, found]);
    }
  }
  return { tsxInline, tsCopies, scriptMotion };
}

export async function findDesignTokenViolationsAsync(scopedFiles?: readonly string[]): Promise<Finding[]> {
  const { css, tsx, testAndGallery, script } = collectDesignTokenFiles(scopedFiles);
  const scopedCssRel =
    scopedFiles !== undefined ? new Set(css.map((file) => relative(SRC, file).replaceAll("\\", "/"))) : undefined;
  const taskMap = new Map<string, TsFileTask>();
  const getTask = (file: string): TsFileTask => {
    let task = taskMap.get(file);
    if (!task) {
      task = { file, tsxIndex: -1, tgIndex: -1, scriptIndex: -1 };
      taskMap.set(file, task);
    }
    return task;
  };
  for (let i = 0; i < tsx.length; i++) getTask(tsx[i]!).tsxIndex = i;
  for (let i = 0; i < testAndGallery.length; i++) getTask(testAndGallery[i]!).tgIndex = i;
  for (let i = 0; i < script.length; i++) getTask(script[i]!).scriptIndex = i;
  const tsTasks = [...taskMap.values()];

  // Start parallel TS/TSX workers BEFORE running CSS/glass checks on the main thread so both overlap.
  const tsPromise = runOxcWorkers({
    scriptUrl: import.meta.url,
    tag: DESIGN_TOKENS_WORKER_TAG,
    items: tsTasks,
    runInline: scanDesignTokensTsBatch,
    merge: (parts): TsBatchResult => ({
      tsxInline: parts.flatMap((part) => part.tsxInline).sort((a, b) => a[0] - b[0]),
      tsCopies: parts.flatMap((part) => part.tsCopies).sort((a, b) => a[0] - b[0]),
      scriptMotion: parts.flatMap((part) => part.scriptMotion).sort((a, b) => a[0] - b[0]),
    }),
  });

  let cssRatchet: Finding[];
  let glass: Finding[];
  let cssCopies: Finding[];
  try {
    const cssBlocksCache = new Map<string, ParsedBlock[]>();
    const parseCss = (file: string): ParsedBlock[] => {
      let blocks = cssBlocksCache.get(file);
      if (blocks === undefined) {
        blocks = parse(readFileSync(file, "utf8"));
        cssBlocksCache.set(file, blocks);
      }
      return blocks;
    };
    cssRatchet = css.flatMap((file) => findingsForFile(file, parseCss(file)));
    glass = glassFindings(scopedCssRel);
    cssCopies = css.flatMap((file) => cssTokenCopies(file, parseCss(file)));
  } catch (err) {
    tsPromise.catch(() => {});
    throw err;
  }

  const tsResults = await tsPromise;
  const tsxInline = tsResults.tsxInline.flatMap(([, items]) => items);
  const tsCopies = tsResults.tsCopies.flatMap(([, items]) => items);
  const scriptMotion = tsResults.scriptMotion.flatMap(([, items]) => items);
  return [...cssRatchet, ...glass, ...tsxInline, ...cssCopies, ...tsCopies, ...scriptMotion];
}

function loadBaseline(): Map<string, number> {
  const baseline = new Map<string, number>();
  if (!existsSync(BASELINE)) return baseline;
  for (const raw of readFileSync(BASELINE, "utf8").split("\n")) {
    if (!raw.trim()) continue;
    const row = JSON.parse(raw) as {
      file: string;
      kind: Finding["kind"];
      property: string;
      values: Record<string, number>;
    };
    if (!row.file || !row.kind || !row.property || !row.values || typeof row.values !== "object") {
      throw new Error(`bad baseline row: ${raw}`);
    }
    for (const [value, count] of Object.entries(row.values)) {
      if (!Number.isInteger(count) || count < 0 || !value) throw new Error(`bad baseline row: ${raw}`);
      baseline.set([row.file, row.kind, row.property, value].join("\t"), count);
    }
  }
  return baseline;
}

function counts(findings: Finding[]): Map<string, number> {
  const out = new Map<string, number>();
  for (const finding of findings) {
    const { line: _line, ...withoutLine } = finding;
    const id = key(withoutLine);
    out.set(id, (out.get(id) ?? 0) + 1);
  }
  return out;
}

function writeBaseline(current: Map<string, number>, previous: Map<string, number>): void {
  const grew = [...current.entries()].filter(([id, count]) => count > (previous.get(id) ?? 0));
  if (grew.length && previous.size) {
    for (const [id, count] of grew) console.error(`baseline would grow: ${count} ${id}`);
    throw new Error("design token baseline is a ratchet; fix new violations before updating it");
  }
  const grouped = new Map<
    string,
    { file: string; kind: Finding["kind"]; property: string; values: Record<string, number> }
  >();
  for (const [id, count] of current) {
    const [file, kind, property, value] = id.split("\t") as [string, Finding["kind"], string, string];
    const groupKey = [file, kind, property].join("\t");
    const row = grouped.get(groupKey) ?? { file, kind, property, values: {} };
    row.values[value] = count;
    grouped.set(groupKey, row);
  }
  const rows = [...grouped.values()]
    .sort((a, b) => `${a.file}\t${a.kind}\t${a.property}`.localeCompare(`${b.file}\t${b.kind}\t${b.property}`))
    .map((row) => JSON.stringify(row));
  writeFileSync(BASELINE, `${rows.join("\n")}\n`);
}

/** How to read a token-copy finding: location and the token to use. */
export function tokenCopyHint(finding: Finding): string {
  const read = finding.file.includes(".gallery.")
    ? `getComputedStyle(...).getPropertyValue("${finding.token}")`
    : `designTokenValue("${finding.token}") from test/support/gridTokens.ts`;
  const use = finding.property === "expect" || finding.property === "compare" ? read : `var(${finding.token})`;
  return `  token copy: ${finding.file}:${finding.line} ${finding.property} "${finding.value}" is ${finding.token} (${finding.sheet}); use ${use}`;
}

export function ratchetErrors(
  current: Map<string, number>,
  baseline: Map<string, number>,
  findings: Finding[] = [],
): string[] {
  const errors: string[] = [];
  for (const [id, count] of current) {
    const allowed = baseline.get(id) ?? 0;
    if (count > allowed) {
      errors.push(`new design token violation (${count} > ${allowed}): ${id}`);
      for (const finding of findings)
        if (finding.kind === "token-copy" && key(finding) === id) errors.push(tokenCopyHint(finding));
    }
  }
  for (const [id, allowed] of baseline) {
    const count = current.get(id) ?? 0;
    if (count < allowed) errors.push(`baseline can shrink (${count} < ${allowed}); run --update-baseline: ${id}`);
  }
  return errors;
}

function report(current: Map<string, number>, baseline: Map<string, number>, findings: Finding[]): number {
  const errors = ratchetErrors(current, baseline, findings);
  for (const error of errors) console.error(error);
  const { shrink, other } = splitShrink(errors);
  // A shrink fails a PR, and only warns on a base run (ratchet-shrink.mjs).
  return (
    other.filter((error) => !error.startsWith("  ")).length +
    (shrinkVerdict("check-design-tokens", shrink) ? shrink.length : 0)
  );
}

/*
 * --fix: rewrite a stylesheet literal to the token holding exactly that value, so a migration shrinks
 * the baseline (fixers before baselines). Rewritten only when all hold:
 *   - a top-level px/ms/s value of a declaration (not inside var(), calc() or any function) in a `.css`
 *     file under src/; TSX inline styles, tests and scripts are left alone;
 *   - a duration (transition/animation, -duration/-delay) equal to a motion-scale step
 *     (--cmux-motion-quick/micro/standard/large). px tokens name one place's measurement, so equality is
 *     often coincidence (see token-copy note above), a radius swap keeps its row while ratchets keyed on
 *     declaration text (check-concentric-containers) would see it as new: px is left for a person;
 *   - the token is pinned: its `:root` literal is its only definition wherever a page or look can set it
 *     (webviews/src incl. galleries, examples/ for looks and themes; tests aside). Tokens set again by
 *     density scaling (pageDensity.css), a look, theme, media query, component or script are not pinned,
 *     so --grid-half-step, --ds-space-*, --ds-radius-*, --cmux-focus-ring-width and menu metrics are never written in.
 *     Motion steps are the exception: the generated scale restates cmux's value under
 *     `:root[data-{agent,cmux}-motion="{off,reduced}"]`, and a look's `agent-pane/theme.css` may tune it
 *     (look-addons motion contract, #56348, bounded by check:look-addons motion-bounds). A step is
 *     fixable when every definition under src/ carries its own value; a look override is then the point;
 *   - the literal is not in a settle item (`--cmux-ease-settle`): its 180 ms is the settle's, and that
 *     token is not pinned (a gallery sets it).
 * Ratchet rows key on the declaration's whole value, so a declaration left with a finding (a token
 * duration beside an `ease` keyword is now an easing row) would look new. --fix carries its allowance to
 * the new value, one for one, only for rewritten lines, never adding a finding; its token-copy row
 * empties and --update-baseline drops it.
 * The step stays as fallback in the scale's form (`0.12s` becomes `var(--cmux-motion-micro, 120ms)`,
 * what gen-motion-scale.py --check expects), so pages without the token's sheet compute the same.
 * Easing keywords are not rewritten: `ease-out` draws the --cmux-ease-out curve but computes differently.
 * Then run --update-baseline.
 */
const FIX_LITERAL = /(?<![\w.#$-])(-?(?:\d+\.?\d*|\.\d+))(px|ms|s)(?![\w-])/y;
const MOTION_STEPS = ["--cmux-motion-quick", "--cmux-motion-micro", "--cmux-motion-standard", "--cmux-motion-large"];
const EXAMPLES = join(ROOT, "..", "examples");

/** Files that can set a token: webviews/src (tests aside) and the looks and themes in examples/. */
function definitionSources(): string[] {
  const walk = (dir: string): string[] =>
    existsSync(dir)
      ? readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
          if (entry.isDirectory() && entry.name === "node_modules") return [];
          const path = join(dir, entry.name);
          if (entry.isDirectory()) return walk(path);
          return /\.(?:css|tsx?|json|js|mjs|html)$/.test(entry.name) && !/\.test\./.test(entry.name) ? [path] : [];
        })
      : [];
  return [...walk(SRC), ...walk(EXAMPLES)];
}

let pinnedCache: Map<string, number> | undefined;
let srcValuesCache: Map<string, string[]> | undefined;

/** Literal values of each custom property set under webviews/src (comments, tests aside). */
function srcDefinitionValues(): Map<string, string[]> {
  if (srcValuesCache) return srcValuesCache;
  const out = new Map<string, string[]>();
  for (const path of definitionSources().filter((file) => file.startsWith(SRC))) {
    const text = readFileSync(path, "utf8")
      .replace(/\/\*[\s\S]*?\*\//g, " ")
      .replace(/^\s*\/\/.*$/gm, " ");
    for (const match of text.matchAll(/(?<![\w-])(--[\w-]+)\s*:\s*([^;}]*)/g)) {
      const list = out.get(match[1]!) ?? [];
      list.push(match[2]!.trim());
      out.set(match[1]!, list);
    }
  }
  srcValuesCache = out;
  return out;
}

/** A motion step every src/ definition sets to its own value (the scale's :root and its off/reduced restatement). */
export function isFixableMotionStep(name: string): boolean {
  const token = designTokens().find((t) => t.name === name);
  if (!token || !MOTION_STEPS.includes(name)) return false;
  const values = srcDefinitionValues().get(name) ?? [];
  return values.length > 0 && values.every((value) => value === token.value);
}

/**
 * Counts where each custom property is set: `--x:` in a sheet or CSS string, `"--x":` as an object key,
 * `setProperty("--x", ...)`. Dynamic setProperty(name) isn't counted; those in src/ set diff/syntax
 * colours (appearance.ts) or gallery knobs, not px or ms tokens.
 */
function definitionCounts(): Map<string, number> {
  if (pinnedCache) return pinnedCache;
  const out = new Map<string, number>();
  for (const path of definitionSources()) {
    // Comments are prose (`//   --cmux-motion-standard: the stylised wipe`), not definitions.
    const text = readFileSync(path, "utf8")
      .replace(/\/\*[\s\S]*?\*\//g, " ")
      .replace(/^\s*\/\/.*$/gm, " ");
    for (const match of text.matchAll(
      /(?<![\w-])(--[\w-]+)\s*:|["'`](--[\w-]+)["'`]\s*:|setProperty\(\s*["'`](--[\w-]+)["'`]/g,
    )) {
      const name = match[1] ?? match[2] ?? match[3]!;
      out.set(name, (out.get(name) ?? 0) + 1);
    }
  }
  pinnedCache = out;
  return out;
}

/** A token whose single plain `:root` literal is the only place that sets it. */
export function isPinnedToken(name: string): boolean {
  return designTokens().some((token) => token.name === name) && definitionCounts().get(name) === 1;
}

/** The token a top-level literal in `property` can become when the swap is pixel-identical. */
function fixToken(property: string, literal: string, item: string): { name: string; value: string } | undefined {
  if (propertyFamily(property) !== "duration" || !/^-?[\d.]+m?s$/i.test(literal) || /settle/.test(item))
    return undefined;
  const number = Number(literal.replace(/m?s$/i, ""));
  const ms = /ms$/i.test(literal) ? number : Math.round(number * 1e6) / 1e3;
  const step = designTokens().find((token) => MOTION_STEPS.includes(token.name) && token.value === `${ms}ms`);
  return step && isFixableMotionStep(step.name) ? { name: step.name, value: step.value } : undefined;
}

/** `value` with each fixable top-level literal swapped for `var(<token>, <token value>)`. */
function fixValue(property: string, value: string): { value: string; swaps: number } {
  let out = "";
  let depth = 0;
  let swaps = 0;
  let itemStart = 0;
  const itemAt = (from: number) => {
    let end = from;
    for (let d = 0; end < value.length && !(d === 0 && value[end] === ","); end++) {
      if (value[end] === "(") d++;
      else if (value[end] === ")") d--;
    }
    return value.slice(itemStart, end);
  };
  for (let i = 0; i < value.length;) {
    const ch = value[i]!;
    if (ch === '"' || ch === "'") {
      const end = value.indexOf(ch, i + 1);
      const stop = end < 0 ? value.length : end + 1;
      out += value.slice(i, stop);
      i = stop;
      continue;
    }
    if (ch === "(") depth++;
    else if (ch === ")") depth--;
    else if (ch === "," && depth === 0) itemStart = i + 1;
    if (depth === 0) {
      FIX_LITERAL.lastIndex = i;
      const match = FIX_LITERAL.exec(value);
      if (match) {
        const token = fixToken(property, match[0], itemAt(i));
        out += token ? `var(${token.name}, ${token.value})` : match[0];
        if (token) swaps++;
        i += match[0].length;
        continue;
      }
    }
    out += ch;
    i++;
  }
  return { value: out, swaps };
}

/** One stylesheet's text with its pixel-identical token swaps made. */
export function fixStylesheet(text: string): { text: string; swaps: number } {
  const edits: { start: number; end: number; text: string }[] = [];
  let swaps = 0;
  for (const block of parse(text)) {
    if (block.selector.startsWith("@") || /^(?:from|to|\d+(?:\.\d+)?%)/.test(block.selector)) continue;
    for (const declaration of block.declarations) {
      if (declaration.property.startsWith("--")) continue;
      const raw = text.slice(declaration.start, declaration.end);
      const lead = /^(?:\s|\/\*[\s\S]*?\*\/)*/.exec(raw)![0].length;
      const body = raw.slice(lead);
      const colon = body.indexOf(":");
      // A comment inside the declaration: leave it to a person.
      if (colon < 1 || body.includes("/*")) continue;
      const fixed = fixValue(declaration.property, body.slice(colon + 1));
      if (!fixed.swaps) continue;
      swaps += fixed.swaps;
      const start = declaration.start + lead + colon + 1;
      edits.push({ start, end: declaration.end, text: fixed.value });
    }
  }
  let out = text;
  for (const edit of edits.sort((a, b) => b.start - a.start))
    out = out.slice(0, edit.start) + edit.text + out.slice(edit.end);
  return { text: out, swaps };
}

/**
 * The baseline after a fix rewrote `rel`: each ratchet finding on a rewritten declaration (same line,
 * selector, property) moves its allowance to the new value's key. Unmatched findings just empty; a
 * match of another kind moves only where the old allowance existed, so the total never grows.
 */
export function carryAllowances(
  baseline: Map<string, number>,
  before: Finding[],
  after: Finding[],
): Map<string, number> {
  const out = new Map(baseline);
  const place = (finding: Finding) => [finding.line, finding.selector, finding.property].join("\t");
  const remaining = new Map<string, Finding[]>();
  for (const finding of after) remaining.set(place(finding), [...(remaining.get(place(finding)) ?? []), finding]);
  for (const finding of before) {
    const { line: _line, ...oldRest } = finding;
    const oldKey = key(oldRest);
    const next = remaining.get(place(finding))?.shift();
    if (!next) continue;
    const { line: _l, ...newRest } = next;
    const newKey = key(newRest);
    const allowed = out.get(oldKey) ?? 0;
    if (newKey === oldKey || allowed <= 0) continue;
    if (allowed === 1) out.delete(oldKey);
    else out.set(oldKey, allowed - 1);
    out.set(newKey, (out.get(newKey) ?? 0) + 1);
  }
  return out;
}

function fixAll(): void {
  let files = 0;
  let total = 0;
  let baseline = loadBaseline();
  for (const path of cssFiles()) {
    const rel = relative(SRC, path).replaceAll("\\", "/");
    const before = readFileSync(path, "utf8");
    const { text, swaps } = fixStylesheet(before);
    if (!swaps || text === before) continue;
    const old = findingsForFile(path);
    writeFileSync(path, text);
    baseline = carryAllowances(baseline, old, findingsForFile(path));
    files++;
    total += swaps;
    console.log(`fixed ${swaps} in ${rel}`);
  }
  if (files) writeBaseline(baseline, new Map());
  console.log(`Design token fix: ${total} literals in ${files} sheets; run --update-baseline to shrink the baseline.`);
}

if (
  !isMainThread &&
  parentPort &&
  workerData &&
  typeof workerData === "object" &&
  (workerData as { __oxcWorker?: string }).__oxcWorker === DESIGN_TOKENS_WORKER_TAG
) {
  const { items } = workerData as { items: IndexedItem<TsFileTask>[] };
  parentPort.postMessage(scanDesignTokensTsBatch(items));
} else if (import.meta.main && process.argv.includes("--fix")) {
  fixAll();
} else if (import.meta.main) {
  const cliArgs = process.argv.slice(2);
  const { explicitScoped, scopedFiles, updateBaseline } = resolveScopedFilesForCli(
    cliArgs,
    process.env.CMUX_WEB_LINT_CHANGED_FILES,
  );
  if (explicitScoped !== undefined && updateBaseline) {
    console.error("Cannot combine --files with --update-baseline; update baselines on the full tree.");
    process.exitCode = 1;
  } else {
    const currentFindings = await findDesignTokenViolationsAsync(scopedFiles);
    const current = counts(currentFindings);
    const fullBaseline = loadBaseline();
    if (updateBaseline) {
      try {
        writeBaseline(current, fullBaseline);
        console.log(`Design token baseline updated: ${current.size} entries.`);
      } catch (error) {
        console.error(error instanceof Error ? error.message : String(error));
        process.exitCode = 1;
      }
    } else if (!fullBaseline.size) {
      console.error(
        `Missing ${relative(ROOT, BASELINE)}; run bun scripts/check-design-tokens.ts --update-baseline once.`,
      );
      process.exitCode = 1;
    } else {
      const scopedRelSet =
        scopedFiles !== undefined
          ? new Set(scopedFiles.map((file) => relative(SRC, file).replaceAll("\\", "/")))
          : undefined;
      const baseline = scopedRelSet ? filterBaselineForFiles(fullBaseline, scopedRelSet) : fullBaseline;
      // Token-only surfaces: every finding is an error; no baseline holds one.
      const strict = findTokenOnlyViolations(scopedRelSet);
      for (const finding of strict)
        console.error(`token-only ${finding.file}:${finding.line} ${finding.property}: ${finding.value}`);
      const errors = report(current, baseline, currentFindings) + strict.length;
      if (!errors) {
        if (scopedFiles !== undefined) {
          console.log(
            `Design token ratchet passed (scoped: ${scopedFiles.length} file(s), ${currentFindings.length} recorded violations).`,
          );
        } else {
          console.log(`Design token ratchet passed: ${currentFindings.length} recorded violations.`);
        }
      }
      process.exitCode = errors ? 1 : 0;
    }
  }
}
