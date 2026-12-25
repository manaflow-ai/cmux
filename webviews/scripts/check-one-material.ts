// One material per surface (design/glass-system.md, "One material per surface"). Leo, 2026-11-21: "our
// poor multi layer glass + web view. we need to properly do that once and for all.", and on the
// prompt rail's hover preview drawn as an opaque box: "shietttt this web thing got disconnected from its
// glass... where is our proper glass redesign?". Every floating web surface draws exactly one material:
// the App's host glass (data-host-glass, ui/glass/hostGlass.ts) with the page's own fill, blur, rim and
// shadow cleared (glass.css HOST GLASS), or the page's one CSS glass (.ui-glass and its level tokens).
// Never both (a double tint), never neither (an opaque or bare box). This check fails:
//
//  a. backdrop  a CSS rule under webviews/src (not tests, galleries, prototypes) that declares a
//               backdrop-filter outside the glass painter: only .ui-glass paints one (glass.css, or a
//               .ui-glass rule whose value is var(--glass-backdrop)). A blur that is not a surface's
//               material (a scroll edge's masked fade, a scrim, the diff header's glass) says why on its
//               rule: `/* one-material-allow: <reason> */` inside the rule or on the line before its
//               selector. The allowed count is pinned (ALLOWED_MAX): it can only shrink. A design mock's
//               stylesheet that only galleries render (DESIGN_MOCK_CSS) is not a live surface and takes no
//               slot; a non-gallery file that loads it fails the check.
//  b. material  such a rule also paints a translucent fill (color-mix with transparent, an alpha, a
//               --*tint* token): a private glass recipe beside .ui-glass, the prompt rail card's bug.
//  c. surface   a component renders a floating surface class (FLOATING) with no data-host-glass mark
//               and no `data-page-glass="<reason>"` of its own, in the agent pane's code (ui/,
//               agent-session/), where the App draws host glass. A marked surface must carry .ui-glass:
//               it is the page's material when the App does not draw (data-host-glass-drawn="0").
//               Files on the backlog (PENDING, and surface-materials.json web_floating_pending) pass
//               and fail as stale once clean.
//  d. host      glass.css's HOST GLASS rules (one per engine gate) do not both clear a drawn surface's
//               fill to transparent, its backdrop-filter to none, its rim and its border; or a stylesheet
//               gives --host-glass-fill a fill other than transparent.
//
// test/one-material.test.ts runs it; `bun scripts/check-one-material.ts` runs it alone. The browser
// half (computed styles of each floating primitive drawn and not drawn) is
// test/one-material-browser.test.ts.
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
export const SRC = join(HERE, "../src");
const MANIFEST = join(HERE, "../../schemas/surface-materials/surface-materials.json");

/** How many backdrop-filter rules may carry `one-material-allow`. Lower it when one goes; never raise it. */
export const ALLOWED_MAX = 27; // 27: the hat fan backing (#51952), merged into base beside this rule

const ALLOW = /one-material-allow:\s*\S/;
const SKIP_FILE = /\.(test|gallery|dom\.test)\.[cm]?[jt]sx?$|\.gallery\.css$/;
const SKIP_DIR = new Set(["node_modules", "prototypes", "prototype", "gallery"]);
const GLASS_CSS = "ui/glass/glass.css";
const NO_FILTER = /^(none|initial|inherit|unset|revert|revert-layer)$/i;

/** The floating surface classes: each is drawn on one material. */
export const FLOATING = [
  "ui-popup",
  "ui-tooltip",
  "ui-notice",
  "ui-dialog",
  "acpmux-composer-box",
  "nt-composer-surface",
  "acpmux-minimap__card",
] as const;
const SURFACE_SCOPES = ["ui/", "agent-session/"];

/** Agent-pane files whose floating surfaces are not yet on one decided material, with why. Shrink only. */
export const PENDING: Record<string, string> = {
  "agent-session/acpmux/SlashMenu.tsx":
    "the slash menu's Listbox shell (shellClassName) takes no host-glass mark yet: page glass",
  "agent-session/acpmux/MentionMenu.tsx":
    "the mention menu's Listbox shell (shellClassName) takes no host-glass mark yet: page glass",
  "agent-session/acpmux/HelpSheet.tsx":
    "drawn in the slash list's place and material (SlashMenu, above); they move to host glass together: page glass",
};
/** Files that render a floating class but no live surface. */
const EXEMPT: Record<string, string> = {};

/** Stylesheets of design mocks that only galleries render: no live surface draws their rules, so their blurs take no
 * allowlist slot. Each stays one: a non-gallery file that loads it fails the check, and so does an entry for a file
 * that is gone. */
export const DESIGN_MOCK_CSS: Record<string, string> = {
  "sidebar/ProjectCapsDesigns.css":
    "the project caps design mocks (ProjectCapsDesigns.tsx), rendered only by the ProjectCaps*.gallery.tsx states; " +
    "the live sidebar draws none of its rules",
  "sidebar/SidebarEdgeFadeDesigns.css":
    "the sidebar edge fade design mocks (SidebarEdgeFadeDesigns.tsx), rendered only by SidebarEdgeFade.gallery.tsx",
};

/** Every script under `dir`, galleries and tests too (the import scan reads who loads a mock). */
function* scripts(dir: string): Generator<string> {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (entry.name !== "node_modules") yield* scripts(full);
    } else if (/\.[cm]?[jt]sx?$/.test(entry.name)) yield full;
  }
}

/** The files under `root` other than galleries and tests that load the design mock `file` or its module. */
export function mockLoaders(root: string, file: string): string[] {
  const stem = file.replace(/\.css$/, "");
  const name = stem.split("/").at(-1)!;
  const loads = new RegExp(`(?:from\\s+|import\\s*\\(?\\s*)["'][^"']*/${name}(?:\\.css|\\.tsx?)?["']`);
  const out: string[] = [];
  for (const full of scripts(root)) {
    const at = relative(root, full);
    if (at.replace(/\.[cm]?[jt]sx?$/, "") === stem || /\.(gallery|test|dom\.test)\.[cm]?[jt]sx?$/.test(at)) continue;
    if (loads.test(readFileSync(full, "utf8"))) out.push(at);
  }
  return out;
}

function* walk(dir: string, ext: RegExp): Generator<string> {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (!SKIP_DIR.has(entry.name)) yield* walk(full, ext);
    } else if (ext.test(entry.name) && !SKIP_FILE.test(entry.name)) yield full;
  }
}

// ---------------------------------------------------------------------------------------------------
// CSS

export interface Rule {
  /** Line of the selector's first character (1-based). */
  line: number;
  selector: string;
  /** Enclosing at-rules and parent selectors. */
  context: string[];
  decls: { prop: string; value: string; line: number }[];
  /** A `one-material-allow` comment inside the rule or on the line before its selector. */
  allowed: boolean;
}

/** Quote-aware CSS comment stripper matching parseCss's quote/comment rules for sound fast-skips. */
export function stripCssComments(css: string): string {
  if (!css.includes("/*")) return css;
  return css.replace(/"[^"]*(?:"|$)|'[^']*(?:'|$)|\/\*[\s\S]*?(?:\*\/|$)/g, (m) => (m[0] === "/" ? "" : m));
}

function isCssWhitespace(code: number, ch: string): boolean {
  if (code <= 32) return code === 32 || code === 9 || code === 10 || code === 13 || code === 12 || code === 11;
  if (code < 127) return false;
  return /\s/.test(ch);
}

/** Every rule of `css` with its declarations; comments read for the allowance, then dropped. */
export function parseCss(css: string): Rule[] {
  const text = css.includes("design-scale:begin")
    ? css.replace(/design-scale:begin[\s\S]*?design-scale:end/g, (block) => block.replace(/[^\n]/g, " "))
    : css;
  const hasAllow = css.includes("one-material-allow:");
  let lines: string[] | undefined;
  const rules: Rule[] = [];
  const stack: Rule[] = [];
  const parts: string[] = [];
  const len = text.length;
  let chunkStart = 0;
  let bufStart = -1;
  let hasNonWs = false;
  let line = 1;
  let i = 0;
  // An allow comment before a selector (or a declaration) belongs to the rule that opens next.
  let pendingAllow = false;
  const takeBuf = (end: number): string => {
    let result: string;
    if (parts.length === 0) {
      result = text.slice(chunkStart, end);
    } else {
      if (end > chunkStart) parts.push(text.slice(chunkStart, end));
      result = parts.join("");
      parts.length = 0;
    }
    chunkStart = end + 1;
    hasNonWs = false;
    return result;
  };
  const flush = (end: number) => {
    pendingAllow = false;
    const decl = takeBuf(end).trim();
    const at = bufStart;
    bufStart = -1;
    const rule = stack.at(-1);
    const colon = decl.indexOf(":");
    if (!rule || colon <= 0) return;
    rule.decls.push({
      prop: decl.slice(0, colon).trim().toLowerCase(),
      value: decl
        .slice(colon + 1)
        .trim()
        .replace(/\s*!important$/, "")
        .replace(/\s+/g, " "),
      line: at,
    });
  };
  while (i < len) {
    const code = text.charCodeAt(i);
    if (code === 47 && text.charCodeAt(i + 1) === 42) {
      if (i > chunkStart) parts.push(text.slice(chunkStart, i));
      const end = text.indexOf("*/", i + 2);
      const stop = end < 0 ? len : end + 2;
      if (hasAllow && ALLOW.test(text.slice(i, stop))) {
        // Inside a rule it allows that rule; before a selector, the rule it opens.
        if (stack.length > 0) stack.at(-1)!.allowed = true;
        if (!hasNonWs) pendingAllow = true;
      }
      let nl = text.indexOf("\n", i + 2);
      while (nl !== -1 && nl < stop) {
        line++;
        nl = text.indexOf("\n", nl + 1);
      }
      i = stop;
      chunkStart = stop;
      continue;
    }
    if (code === 34 || code === 39) {
      const end = text.indexOf(code === 34 ? '"' : "'", i + 1);
      hasNonWs = true;
      i = end < 0 ? len : end + 1;
      continue;
    }
    if (code === 10) line++;
    else if (bufStart < 0 && !isCssWhitespace(code, text[i]!)) bufStart = line;
    if (code === 123) {
      const selector = takeBuf(i).trim().replace(/\s+/g, " ");
      const start = bufStart < 0 ? line : bufStart;
      bufStart = -1;
      let ruleAllowed = pendingAllow;
      if (!ruleAllowed && hasAllow) {
        lines ??= css.split("\n");
        ruleAllowed = ALLOW.test(lines[start - 2] ?? "") || ALLOW.test(lines[start - 1] ?? "");
      }
      rules.push({
        line: start,
        selector,
        context: stack.map((rule) => rule.selector),
        decls: [],
        allowed: ruleAllowed,
      });
      pendingAllow = false;
      stack.push(rules.at(-1)!);
    } else if (code === 125) {
      flush(i);
      stack.pop();
    } else if (code === 59) {
      flush(i);
    } else if (!hasNonWs && !isCssWhitespace(code, text[i]!)) {
      hasNonWs = true;
    }
    i++;
  }
  return rules;
}

const BACKDROP = new Set(["backdrop-filter", "-webkit-backdrop-filter"]);
const FILL = new Set(["background", "background-color"]);
/** A fill that lets what is under it through: a mix toward transparent, an alpha, or a tint token. */
export function translucent(value: string): boolean {
  if (/\btransparent\b/.test(value) && /color-mix|gradient/.test(value)) return true;
  if (/rgba\(|hsla\(|\/\s*(0?\.\d+|\d{1,2}(\.\d+)?%)\s*\)/.test(value)) return true;
  return /var\(--[\w-]*(tint|glass|veil|frost)[\w-]*/.test(value);
}

/** Whether the rule is .ui-glass's own painter: glass.css's glass, or a .ui-glass rule reading its token. */
function painter(file: string, rule: Rule, value: string): boolean {
  const glassSelector =
    /\.ui-glass\b/.test(rule.selector) || rule.context.some((parent) => /\.ui-glass\b/.test(parent));
  if (file === GLASS_CSS) return glassSelector || /\[data-host-glass\]/.test(rule.selector);
  return glassSelector && /^var\(--glass-backdrop\)$/.test(value);
}

export interface CssFindings {
  /** `file:line: [rule] selector { ... }` for each rule that fails. */
  errors: string[];
  /** Each allowed rule, `file:line: selector`. */
  allowed: string[];
}

/** Rules a and b for one stylesheet. */
export function backdropRules(css: string, file: string, parsedRules?: Rule[]): CssFindings {
  if (!parsedRules && !/backdrop-filter/i.test(stripCssComments(css))) return { errors: [], allowed: [] };
  const errors: string[] = [];
  const allowed: string[] = [];
  for (const rule of parsedRules ?? parseCss(css)) {
    const filters = rule.decls.filter((decl) => BACKDROP.has(decl.prop) && !NO_FILTER.test(decl.value));
    if (filters.length === 0) continue;
    if (filters.every((decl) => painter(file, rule, decl.value))) continue;
    if (rule.allowed) {
      allowed.push(`${file}:${rule.line}: ${rule.selector}`);
      continue;
    }
    const fill = rule.decls.find((decl) => FILL.has(decl.prop) && translucent(decl.value));
    const where = `${file}:${rule.line}: ${rule.selector}`;
    if (fill)
      errors.push(
        `${where} [material] paints its own glass (${fill.prop}: ${fill.value}; backdrop-filter: ${filters[0]!.value}) ` +
          "outside .ui-glass: put the surface on .ui-glass and its level tokens (--glass-tint, --glass-backdrop)",
      );
    else
      errors.push(
        `${where} [backdrop] declares backdrop-filter: ${filters[0]!.value} outside the .ui-glass painter: ` +
          "use .ui-glass (--glass-backdrop), or say why it is no surface's material: /* one-material-allow: <reason> */",
      );
  }
  return { errors, allowed };
}

/** Rule d over glass.css: each HOST GLASS rule clears a drawn surface's whole material. */
export function hostGlassRule(css: string, parsedRules?: Rule[]): string[] {
  const errors: string[] = [];
  const drawn = (parsedRules ?? parseCss(css)).filter(
    (rule) => /\[data-host-glass-drawn="1"\]/.test(rule.selector) && /\[data-host-glass\]/.test(rule.selector),
  );
  if (drawn.length < 2)
    errors.push(
      `${GLASS_CSS}: [host] expected the HOST GLASS rule for Chromium and for both engines, found ${drawn.length}`,
    );
  const conditions = new Set<string>();
  for (const rule of drawn) {
    const value = (prop: string) => rule.decls.find((decl) => decl.prop === prop)?.value;
    const where = `${GLASS_CSS}:${rule.line}: [host]`;
    const fill = value("background") ?? value("background-color");
    if (!fill || !/^(transparent|var\(--host-glass-fill, ?transparent\))$/.test(fill))
      errors.push(
        `${where} a drawn surface keeps a fill of its own (${fill ?? "none set"}): the App's glass is its one material`,
      );
    for (const prop of BACKDROP)
      if (value(prop) !== "none")
        errors.push(
          `${where} a drawn surface keeps ${prop}: ${value(prop) ?? "unset"}; only the cover's in-place blur may stay`,
        );
    const shadow = value("box-shadow");
    if (!shadow || !/^(none|var\(--host-glass-edge, ?none\))$/.test(shadow))
      errors.push(`${where} a drawn surface keeps a rim or shadow of its own (${shadow ?? "unset"})`);
    if (value("border-color") !== "transparent") errors.push(`${where} a drawn surface keeps its border's color`);
    // The decision: the same states for both engine gates (drawn, not keeping the underlay, cover only
    // where the page blurs in place). The class list and the root's engine gate may differ.
    conditions.add(
      rule.selector
        .replace(/^:root\S*\s+/, "")
        .replace(/:is\(\.ui-glass, \.ui-tooltip\)$|\.ui-glass\.ui-glass$/, "")
        .replace(/\s+/g, " "),
    );
    if (!/\[data-glass-keeps-underlay\]/.test(rule.selector) || !/\[data-glass-over\]/.test(rule.selector))
      errors.push(
        `${where} the rule must leave the page's glass on a surface over the composer and on a cover with nothing blurred`,
      );
  }
  if (conditions.size > 1)
    errors.push(`${GLASS_CSS}: [host] the HOST GLASS rules decide differently: ${[...conditions].join(" | ")}`);
  return errors;
}

/** Clear, or a look's own menu fill (--menu-fill, #46846: off by default, transparent unless a look sets it). */
const HOST_FILL_OK = /^(transparent|var\(--menu-fill, ?transparent\))$/;

/** Rule d's other half: no stylesheet lays a fill of its own on the App's glass. */
export function hostFills(css: string, file: string, parsedRules?: Rule[]): string[] {
  if (!parsedRules && !/--host-glass-fill/i.test(stripCssComments(css))) return [];
  const errors: string[] = [];
  for (const rule of parsedRules ?? parseCss(css))
    for (const decl of rule.decls)
      if (decl.prop === "--host-glass-fill" && !HOST_FILL_OK.test(decl.value))
        errors.push(
          `${file}:${decl.line}: [host] --host-glass-fill: ${decl.value} lays a second tint on the App's glass`,
        );
  return errors;
}

// ---------------------------------------------------------------------------------------------------
// TSX (rule c)

/** Each JSX opening tag: its offset and text (to its closing `>` outside braces and strings). */
export function* openingTags(text: string): Generator<{ offset: number; tag: string }> {
  const start = /<[A-Za-z][\w.]*/g;
  for (let match = start.exec(text); match; match = start.exec(text)) {
    let depth = 0;
    let quote = "";
    let index = match.index + match[0].length;
    for (; index < text.length; index++) {
      const char = text[index]!;
      if (quote) {
        if (char === "\\") index++;
        else if (char === quote) quote = "";
        continue;
      }
      if (text.startsWith("//", index)) {
        const end = text.indexOf("\n", index);
        index = end < 0 ? text.length : end;
        continue;
      }
      if (text.startsWith("/*", index)) {
        const end = text.indexOf("*/", index + 2);
        index = end < 0 ? text.length : end + 1;
        continue;
      }
      if (char === '"' || char === "'" || char === "`") quote = char;
      else if (char === "{") depth++;
      else if (char === "}") depth--;
      else if (depth === 0 && char === ">") break;
      else if (depth === 0 && char === "<") break;
    }
    if (text[index] === ">") yield { offset: match.index, tag: text.slice(match.index, index + 1) };
  }
}

/** The classes a tag's `className` (or `*ClassName`) attributes name in their string literals. */
export function tagClasses(tag: string): string[] {
  const out: string[] = [];
  const attribute = /\b(\w*[cC]lassName)\s*=\s*/g;
  for (let match = attribute.exec(tag); match; match = attribute.exec(tag)) {
    let index = match.index + match[0].length;
    const open = tag[index];
    let value = "";
    if (open === '"' || open === "'") value = tag.slice(index, tag.indexOf(open, index + 1) + 1);
    else if (open === "{") {
      let depth = 0;
      for (; index < tag.length; index++) {
        if (tag[index] === "{") depth++;
        else if (tag[index] === "}" && --depth === 0) break;
      }
      value = tag.slice(match.index + match[0].length, index + 1);
    }
    for (const literal of value.matchAll(/"([^"]*)"|'([^']*)'|`([^`]*)`/g))
      out.push(...(literal[1] ?? literal[2] ?? literal[3] ?? "").replace(/\$\{[^}]*\}/g, " ").split(/\s+/));
  }
  return out.filter(Boolean);
}

const HOST_MARK = /(?:^|[\s{,])["']?data-host-glass["']?\s*[=:]/;
const PAGE_MARK = /\bdata-page-glass\s*=\s*["'{][^"'}]*\S/;

const SURFACE_HINT = new RegExp(
  `hostGlass=\\{false\\}|${FLOATING.map((name) => name.replace(/[-_]/g, "\\$&")).join("|")}`,
);

function createLineLookup(text: string): (offset: number) => number {
  const starts: number[] = [0];
  let nl = text.indexOf("\n");
  while (nl !== -1) {
    starts.push(nl + 1);
    nl = text.indexOf("\n", nl + 1);
  }
  return (offset: number) => {
    let lo = 0;
    let hi = starts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >>> 1;
      if (starts[mid]! <= offset) lo = mid;
      else hi = mid - 1;
    }
    return lo + 1;
  };
}

/** Rule c for one component: `line: message` for each floating surface on no decided material. */
export function unmarkedSurfaces(text: string): { line: number; message: string }[] {
  if (!SURFACE_HINT.test(text)) return [];
  const out: { line: number; message: string }[] = [];
  let lineOf: ((offset: number) => number) | undefined;
  const getLine = (offset: number) => (lineOf ??= createLineLookup(text))(offset);
  // A class list held in a const of the same file (`const popupClassName = cx("ui-popup ui-glass", ...)`).
  const held: { re: RegExp; list: string[] }[] = [];
  for (const match of text.matchAll(/\bconst\s+(\w+)\s*=\s*(cx\([^;]*?\)|"[^"]*"|`[^`]*`);/g))
    held.push({
      re: new RegExp(`[cC]lassName\\s*=\\s*\\{[^}]*\\b${match[1]!}\\b`),
      list: [...match[2]!.matchAll(/"([^"]*)"|`([^`]*)`/g)].flatMap((m) => (m[1] ?? m[2] ?? "").split(/\s+/)),
    });
  for (const { offset, tag } of openingTags(text)) {
    // A surface that opts out of the App's glass (ui/Popover.tsx hostGlass={false}) says why.
    if (/\bhostGlass=\{false\}/.test(tag) && !PAGE_MARK.test(tag)) {
      out.push({
        line: getLine(offset),
        message: 'hostGlass={false} with no data-page-glass="<reason>": say why it keeps the page\'s glass',
      });
      continue;
    }
    const classes = tagClasses(tag);
    for (const { re, list } of held) if (re.test(tag)) classes.push(...list);
    const floating = FLOATING.filter((name) => classes.includes(name));
    if (floating.length === 0) continue;
    const line = getLine(offset);
    // ui/Popover.tsx marks its popup for the App's popover glass and wears .ui-glass itself unless
    // hostGlass={false} (handled above): a class passed to it is on a decided surface.
    if (/^<Popover\b/.test(tag)) continue;
    const host = HOST_MARK.test(tag) && !/\bhostGlass=\{false\}/.test(tag);
    if (host && !classes.includes("ui-glass") && !/ui-glass/.test(tag))
      out.push({
        line,
        message: `a .${floating[0]} marked for the App's glass without .ui-glass: when the App does not draw it, it has no material`,
      });
    else if (!host && !PAGE_MARK.test(tag))
      out.push({
        line,
        message:
          `a .${floating[0]} with no data-host-glass="menu|popover|chip" and no data-page-glass="<reason>": ` +
          "decide its one material (ui/glass/hostGlass.ts)",
      });
  }
  return out;
}

function pendingFiles(): Record<string, string> {
  let manifest: { web_floating_pending?: Record<string, string> } = {};
  try {
    manifest = JSON.parse(readFileSync(MANIFEST, "utf8"));
  } catch {
    // No manifest (a fixture root): only this script's backlog.
  }
  return { ...manifest.web_floating_pending, ...PENDING };
}

// ---------------------------------------------------------------------------------------------------

export interface Report {
  errors: string[];
  allowed: string[];
}

/** Every finding under `root` (webviews/src by default). */
export function checkOneMaterial(root = SRC, options: { pin?: number; pending?: Record<string, string> } = {}): Report {
  const errors: string[] = [];
  const allowed: string[] = [];
  const mocks = new Set<string>();
  const cssSlots: ({ kind: "mock"; file: string } | { kind: "errors"; list: string[] })[] = [];
  const cssAllowed: string[] = [];
  const mockChecks = new Map<string, { stem: string; name: string; loads: RegExp; loaders: string[] }>();

  // Walk once for CSS files (collecting mock CSS entries to check in a single script pass) and once for scripts.
  for (const full of walk(root, /\.css$/)) {
    const file = relative(root, full);
    if (DESIGN_MOCK_CSS[file]) {
      mocks.add(file);
      cssSlots.push({ kind: "mock", file });
      const stem = file.replace(/\.css$/, "");
      const name = stem.split("/").at(-1)!;
      mockChecks.set(file, {
        stem,
        name,
        loads: new RegExp(`(?:from\\s+|import\\s*\\(?\\s*)["'][^"']*/${name}(?:\\.css|\\.tsx?)?["']`),
        loaders: [],
      });
      continue;
    }
    const css = readFileSync(full, "utf8");
    const stripped = stripCssComments(css);
    const hasBackdrop = /backdrop-filter/i.test(stripped);
    const hasHostFill = /--host-glass-fill/i.test(stripped);
    if (!hasBackdrop && !hasHostFill && file !== GLASS_CSS) continue;
    const parsed = parseCss(css);
    const fileErrors: string[] = [];
    if (hasBackdrop) {
      const found = backdropRules(css, file, parsed);
      fileErrors.push(...found.errors);
      cssAllowed.push(...found.allowed);
    }
    if (hasHostFill) fileErrors.push(...hostFills(css, file, parsed));
    if (file === GLASS_CSS) fileErrors.push(...hostGlassRule(css, parsed));
    if (fileErrors.length > 0) cssSlots.push({ kind: "errors", list: fileErrors });
  }

  // Single script walk handles: (1) design-mock loader detection across all scripts, (2) inline backdrop-filter
  // checks across non-skipped .ts/.tsx, and (3) unmarked floating surface checks across scoped .tsx files.
  const pending = options.pending ?? pendingFiles();
  const unclean = new Set<string>();
  const scriptErrors: string[] = [];
  const scriptAllowed: string[] = [];
  const surfaceErrors: string[] = [];
  const mockCheckList = [...mockChecks.values()];

  const walkAllScripts = (dir: string, inSkippedDir: boolean) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.isDirectory()) {
        if (entry.name === "node_modules") continue;
        walkAllScripts(join(dir, entry.name), inSkippedDir || SKIP_DIR.has(entry.name));
        continue;
      }
      if (!/\.[cm]?[jt]sx?$/.test(entry.name)) continue;
      const full = join(dir, entry.name);
      const file = relative(root, full);
      const isTsOrTsx = !inSkippedDir && /\.tsx?$/.test(entry.name) && !SKIP_FILE.test(entry.name);
      const isSurfaceCandidate =
        isTsOrTsx &&
        entry.name.endsWith(".tsx") &&
        SURFACE_SCOPES.some((scope) => file.startsWith(scope)) &&
        !EXEMPT[file];
      const checkMock = mockCheckList.length > 0 && !/\.(gallery|test|dom\.test)\.[cm]?[jt]sx?$/.test(file);
      if (!isTsOrTsx && !checkMock) continue;

      const raw = readFileSync(full, "utf8");
      if (checkMock) {
        const stemBase = file.replace(/\.[cm]?[jt]sx?$/, "");
        for (const mc of mockCheckList) {
          if (stemBase !== mc.stem && raw.includes(mc.name) && mc.loads.test(raw)) mc.loaders.push(file);
        }
      }
      if (isTsOrTsx && (raw.includes("backdrop-filter") || raw.includes("backdropFilter"))) {
        const lines = raw.split("\n");
        lines.forEach((text, index) => {
          const write = text.match(/(?:-webkit-)?backdrop-filter\s*:\s*([^;"'`]+)|backdropFilter\s*[:=]\s*([^,;}\n]+)/);
          if (!write || /^\s*(\/\/|\*)/.test(text)) return;
          const value = (write[1] ?? write[2] ?? "").trim().replace(/^["'`]|["'`]$/g, "");
          if (NO_FILTER.test(value) || /^none\b/.test(value) || /^"?none"?$/.test(value)) return;
          if (ALLOW.test(text) || ALLOW.test(lines[index - 1] ?? "") || ALLOW.test(lines[index - 2] ?? "")) {
            scriptAllowed.push(`${file}:${index + 1}: ${text.trim()}`);
            return;
          }
          scriptErrors.push(
            `${file}:${index + 1}: [backdrop] a script writes backdrop-filter: ${value} outside the .ui-glass painter: ` +
              "/* one-material-allow: <reason> */",
          );
        });
      }
      if (isSurfaceCandidate) {
        const found = unmarkedSurfaces(raw);
        if (found.length > 0) {
          unclean.add(file);
          if (!pending[file]) {
            for (const { line, message } of found) surfaceErrors.push(`${file}:${line}: [surface] ${message}`);
          }
        }
      }
    }
  };
  walkAllScripts(root, false);

  // Preserve exact original emission order (CSS files & mock loaders in walk order, then scripts, then surfaces).
  for (const slot of cssSlots) {
    if (slot.kind === "mock") {
      for (const loader of mockChecks.get(slot.file)!.loaders) {
        errors.push(
          `${loader}: [mock] loads ${slot.file}, a gallery-only design mock (DESIGN_MOCK_CSS): a live surface now draws it, so its rules take the one-material check`,
        );
      }
    } else {
      errors.push(...slot.list);
    }
  }
  errors.push(...scriptErrors, ...surfaceErrors);
  allowed.push(...cssAllowed, ...scriptAllowed);
  for (const file of Object.keys(PENDING))
    if (!unclean.has(file))
      errors.push(`check-one-material.ts PENDING: [surface] ${file} is clean or gone now: remove it`);
  if (root === SRC)
    for (const file of Object.keys(DESIGN_MOCK_CSS))
      if (!mocks.has(file)) errors.push(`check-one-material.ts DESIGN_MOCK_CSS: ${file} is gone: remove it`);
  const pin = options.pin ?? ALLOWED_MAX;
  if (allowed.length > pin)
    errors.push(
      `[allowlist] ${allowed.length} backdrop filters carry one-material-allow, past the pinned ${pin}: ` +
        "the allowlist only shrinks; put the new one on .ui-glass",
    );
  else if (allowed.length < pin && options.pin === undefined)
    errors.push(
      `[allowlist] ${allowed.length} allowed now: lower ALLOWED_MAX in scripts/check-one-material.ts to ${allowed.length}`,
    );
  return { errors, allowed };
}

if (import.meta.main) {
  const { errors, allowed } = checkOneMaterial();
  if (process.argv.includes("--list")) for (const line of allowed) console.log(`allowed ${line}`);
  if (errors.length > 0) {
    console.error("One material per surface (design/glass-system.md): each floating surface draws one glass.");
    for (const line of errors) console.error(`  ${line}`);
    process.exit(1);
  }
  console.log(`check-one-material: every surface draws one material (${allowed.length} allowed non-material blurs)`);
}
