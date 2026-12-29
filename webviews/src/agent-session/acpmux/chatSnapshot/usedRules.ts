// The page's sheets beside its main one, cut to what a copy can use. They hold every chunk's rules
// (the markdown and diff viewers' inlined CSS, a chat font's face as a data URL): about 480k
// characters on a real chat, more than the whole copy may take (shared.ts SNAPSHOT_MAX_CHARS), so a
// copy that carried them whole was never kept. A rule stays when every class and id its selectors
// need is on some element of the copy, or on `<html>` or `<body>`; a face or keyframes stays when
// what is kept names it. A superset of the rules that match, found in one pass over the copy and one
// over the rules, with no selector matching.

/// The class names and ids the copy's elements (and the document's root and body) carry.
export type UsedNames = { classes: Set<string>; ids: Set<string> };

export function usedNames(elements: Iterable<Element>): UsedNames {
  const classes = new Set<string>();
  const ids = new Set<string>();
  for (const element of elements) {
    const cl = element.classList;
    for (let i = 0; i < cl.length; i += 1) classes.add(cl[i]!);
    if (element.id) ids.add(element.id);
  }
  return { classes, ids };
}

const UNESCAPE_RE = /\\(.)/g;
const KEYFRAMES_RE = /^@(?:-webkit-)?keyframes/;
const EDGE_QUOTES_RE = /^["']|["']$/g;

function isNameChar(code: number): boolean {
  return (
    (code >= 97 && code <= 122) ||
    (code >= 65 && code <= 90) ||
    (code >= 48 && code <= 57) ||
    code === 95 ||
    code === 45
  );
}

/// Strip functional pseudo-class arguments `(...)` and attribute selectors `[...]` using slices.
function requiredSlice(text: string, start: number, end: number): string {
  let out = "";
  let depth = 0;
  let chunkStart = start;
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 40 || c === 91) {
      if (depth === 0 && i > chunkStart) out += text.slice(chunkStart, i);
      depth += 1;
    } else if (c === 41 || c === 93) {
      if (depth > 0) {
        depth -= 1;
        if (depth === 0) chunkStart = i + 1;
      }
    }
  }
  if (depth === 0 && chunkStart < end) out += text.slice(chunkStart, end);
  return out;
}

/// Whether all top-level `.class` and `#id` tokens in `text[start..end)` (which contains no `(` or `[`) are in `used`.
function plainSelectorFits(text: string, start: number, end: number, used: UsedNames): boolean {
  let i = start;
  while (i < end) {
    const c = text.charCodeAt(i);
    if (c !== 46 && c !== 35) {
      i += 1;
      continue;
    }
    const tokenStart = i + 1;
    let j = tokenStart;
    let hasEscape = false;
    while (j < end) {
      const ch = text.charCodeAt(j);
      if (ch === 92) {
        if (j + 1 >= end) break;
        const next = text.charCodeAt(j + 1);
        if (next === 10 || next === 13 || next === 0x2028 || next === 0x2029) break;
        hasEscape = true;
        j += 2;
      } else if (isNameChar(ch)) {
        j += 1;
      } else {
        break;
      }
    }
    if (j > tokenStart) {
      const raw = text.slice(tokenStart, j);
      const name = hasEscape ? raw.replace(UNESCAPE_RE, "$1") : raw;
      if (c === 46 ? !used.classes.has(name) : !used.ids.has(name)) return false;
      i = j;
    } else {
      i += 1;
    }
  }
  return true;
}

function segmentFits(text: string, start: number, end: number, used: UsedNames): boolean {
  let hasGroup = false;
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 40 || c === 91) {
      hasGroup = true;
      break;
    }
  }
  if (!hasGroup) return plainSelectorFits(text, start, end, used);
  const req = requiredSlice(text, start, end);
  return plainSelectorFits(req, 0, req.length, used);
}

function selectorListFits(text: string, used: UsedNames): boolean {
  const len = text.length;
  if (!text.includes(",")) return segmentFits(text, 0, len, used);
  let depth = 0;
  let start = 0;
  for (let at = 0; at < len; at += 1) {
    const c = text.charCodeAt(at);
    if (c === 40 || c === 91) depth += 1;
    else if (c === 41 || c === 93) depth -= 1;
    else if (c === 44 && depth === 0) {
      if (segmentFits(text, start, at, used)) return true;
      start = at + 1;
    }
  }
  return segmentFits(text, start, len, used);
}

type Deferred = { name: string; text: string };

/// Kept rules' text, and the faces and keyframes left to decide once all kept text is known.
function keep(rules: CSSRuleList, used: UsedNames, faces: Deferred[], frames: Deferred[]): string[] {
  const kept: string[] = [];
  for (let r = 0; r < rules.length; r += 1) {
    const rule = rules[r]!;
    const style = rule as CSSStyleRule;
    if (typeof style.selectorText === "string") {
      if (selectorListFits(style.selectorText, used)) kept.push(rule.cssText);
      continue;
    }
    const group = rule as CSSGroupingRule;
    const face = rule.constructor?.name === "CSSFontFaceRule" || rule.cssText.startsWith("@font-face");
    if (face) {
      const family = (rule as CSSFontFaceRule).style?.getPropertyValue("font-family") ?? "";
      faces.push({ name: family.replace(EDGE_QUOTES_RE, "").trim(), text: rule.cssText });
      continue;
    }
    const keyframes = rule as CSSKeyframesRule;
    if (typeof keyframes.name === "string" && rule.cssText.startsWith("@")) {
      if (KEYFRAMES_RE.test(rule.cssText)) {
        frames.push({ name: keyframes.name, text: rule.cssText });
        continue;
      }
    }
    if (group.cssRules && "insertRule" in group) {
      // @media, @supports, @container, @layer blocks: kept with what they hold that is kept.
      const inner = keep(group.cssRules, used, faces, frames);
      if (inner.length === 0) continue;
      const head = rule.cssText.slice(0, rule.cssText.indexOf("{"));
      kept.push(`${head}{\n${inner.join("\n")}\n}`);
      continue;
    }
    // @property, @layer and @namespace statements and the like: small, kept.
    kept.push(rule.cssText);
  }
  return kept;
}

/// `sheet` cut to what a copy of `used` can use, as text; empty when nothing is.
/// `alsoNamed` is other text that may name a face or keyframes (the copy's inline styles, the
/// root's variables).
export function usedRules(sheet: CSSStyleSheet, used: UsedNames, alsoNamed: string): string {
  let rules: CSSRuleList;
  try {
    rules = sheet.cssRules;
  } catch {
    return "";
  }
  const faces: Deferred[] = [];
  const frames: Deferred[] = [];
  const kept = keep(rules, used, faces, frames);
  const keptText = kept.join("\n");
  if (faces.length === 0 && frames.length === 0) return keptText;
  const named = `${keptText}\n${alsoNamed}`;
  const extra: string[] = [];
  for (let i = 0; i < faces.length; i += 1) {
    const item = faces[i]!;
    if (item.name && named.includes(item.name)) extra.push(item.text);
  }
  for (let i = 0; i < frames.length; i += 1) {
    const item = frames[i]!;
    if (item.name && named.includes(item.name)) extra.push(item.text);
  }
  if (extra.length === 0) return keptText;
  return keptText ? `${extra.join("\n")}\n${keptText}` : extra.join("\n");
}
