import postcss from "postcss";

function topLevelEndOffsets(css) {
  const offsets = new Set();
  for (const node of postcss.parse(css).nodes) {
    const end = node.source?.end?.offset;
    if (typeof end === "number") offsets.add(end);
  }
  return offsets;
}

function isUrlStart(css, index) {
  if (index + 4 > css.length) return false;
  const c0 = css.charCodeAt(index) | 32;
  const c1 = css.charCodeAt(index + 1) | 32;
  const c2 = css.charCodeAt(index + 2) | 32;
  if (c0 !== 117 || c1 !== 114 || c2 !== 108 || css.charCodeAt(index + 3) !== 40) return false;
  if (index === 0) return true;
  const prev = css.charCodeAt(index - 1);
  return !(
    (prev >= 65 && prev <= 90) ||
    (prev >= 97 && prev <= 122) ||
    (prev >= 48 && prev <= 57) ||
    prev === 95 ||
    prev === 45 ||
    prev >= 128
  );
}

/**
 * Fast top-level CSS node end-offset scanner matching `postcss.parse(css).nodes` for valid CSS.
 * Records end offsets `<= limit` for top-level rules (`}`), at-rules (`}` or `;`), and standalone
 * top-level comments (`/* ... *\/` when no rule/at-rule header has started). Returns `null` on
 * malformed nesting, unclosed delimiters, or a non-delimited EOF node so callers fall back to
 * full `postcss.parse`.
 */
export function scanTopLevelEndOffsets(css, limit = css.length) {
  const offsets = new Set();
  const len = css.length;
  let depth = 0;
  let nest = 0;
  let quote = 0;
  let hasToken = false;
  for (let i = 0; i < len; i += 1) {
    const ch = css.charCodeAt(i);
    if (quote) {
      if (ch === 92) {
        i += 1;
        continue;
      }
      if (ch === quote) quote = 0;
      continue;
    }
    if (ch === 92) {
      if (depth === 0) hasToken = true;
      i += 1;
      continue;
    }
    if (ch === 47 && css.charCodeAt(i + 1) === 42) {
      const end = css.indexOf("*/", i + 2);
      if (end < 0) return null;
      i = end + 1;
      if (depth === 0 && nest === 0 && !hasToken && i + 1 <= limit) offsets.add(i + 1);
      continue;
    }
    if (ch === 34 || ch === 39) {
      if (depth === 0) hasToken = true;
      quote = ch;
      continue;
    }
    if ((ch === 117 || ch === 85) && isUrlStart(css, i)) {
      if (depth === 0) hasToken = true;
      i += 4;
      let urlQuote = 0;
      while (i < len) {
        const u = css.charCodeAt(i);
        if (!urlQuote && u === 47 && css.charCodeAt(i + 1) === 42) {
          const end = css.indexOf("*/", i + 2);
          if (end < 0) return null;
          i = end + 2;
          continue;
        }
        if (u === 92) {
          i += 2;
          continue;
        }
        if (urlQuote) {
          if (u === urlQuote) urlQuote = 0;
        } else if (u === 34 || u === 39) {
          urlQuote = u;
        } else if (u === 41) {
          break;
        }
        i += 1;
      }
      if (i >= len || urlQuote !== 0) return null;
      continue;
    }
    if (ch === 123) {
      depth += 1;
    } else if (ch === 125) {
      depth -= 1;
      if (depth < 0) return null;
      if (depth === 0) {
        if (nest !== 0) return null;
        if (i + 1 <= limit) offsets.add(i + 1);
        hasToken = false;
      }
    } else if (ch === 40 || ch === 91) {
      if (depth === 0) hasToken = true;
      nest += 1;
    } else if (ch === 41 || ch === 93) {
      nest -= 1;
      if (nest < 0) return null;
    } else if (ch === 59 && depth === 0 && nest === 0) {
      if (hasToken && i + 1 <= limit) offsets.add(i + 1);
      hasToken = false;
    } else if (depth === 0 && ch !== 32 && ch !== 9 && ch !== 10 && ch !== 13 && ch !== 12 && ch !== 0xfeff) {
      hasToken = true;
    }
  }
  if (depth !== 0 || nest !== 0 || quote !== 0 || hasToken) return null;
  return offsets;
}

/**
 * Factors only bytes that are identical in every stylesheet and end at a top-level PostCSS node.
 * A character-prefix check alone can cut through an @media/@layer block or a quoted value.
 */
export function factorSharedCss(styles) {
  if (!styles.length) throw new Error("Pages CSS has no stylesheets");
  const first = styles[0];
  let commonLength = first.length;
  for (let i = 1; i < styles.length && commonLength > 0; i += 1) {
    const style = styles[i];
    if (style.length < commonLength) commonLength = style.length;
    if (commonLength === 0) break;
    if (style.charCodeAt(0) !== first.charCodeAt(0)) {
      commonLength = 0;
      break;
    }
    let lo = 1;
    let hi = commonLength;
    while (lo < hi) {
      const mid = (lo + hi + 1) >>> 1;
      if (style.startsWith(first.slice(lo, mid), lo)) lo = mid;
      else hi = mid - 1;
    }
    commonLength = lo;
  }

  // All stylesheets share the exact byte prefix [0, commonLength). Scanning `first` once locates
  // every complete top-level node ending at or before commonLength without building a full PostCSS
  // AST; malformed or non-delimited EOF syntax falls back to `postcss.parse`. Because CSS top-level
  // nodes close left-to-right at `}`, `;`, or `*/`, an offset strictly before commonLength (or
  // closed by a delimiter at commonLength) is guaranteed to be the same boundary in every
  // stylesheet; only a non-delimited EOF node at first.length === commonLength needs verifying
  // against the others.
  const firstBoundaries = scanTopLevelEndOffsets(first, commonLength) ?? topLevelEndOffsets(first);
  let extraBoundaries = null;
  const isBoundaryEverywhere = (offset) => {
    if (!firstBoundaries.has(offset)) return false;
    if (offset < commonLength) return true;
    if (offset < first.length) return true;
    const prefix = first.slice(0, offset);
    if (prefix.endsWith("}") || prefix.endsWith(";") || prefix.endsWith("*/")) return true;
    extraBoundaries ??= styles.slice(1).map((style) => topLevelEndOffsets(style));
    return extraBoundaries.every((set) => set.has(offset));
  };

  while (commonLength > 0 && !isBoundaryEverywhere(commonLength)) commonLength -= 1;
  if (!commonLength) throw new Error("Pages CSS has no exact shared complete-rule prefix");
  const shared = first.slice(0, commonLength);
  // Moving CSS from an inline <style> to __shared changes the base directory for relative URLs.
  // Fragment/data URLs are document-independent; keep a future asset-bearing prefix inline.
  const urls = [...shared.matchAll(/url\(\s*(?:(['"])(.*?)\1|([^\s)]+))\s*\)/gi)];
  const unsafe = urls.find((match) => !/^(?:#|data:|blob:|about:)/i.test(match[2] ?? match[3] ?? ""));
  if (unsafe) throw new Error(`Pages CSS shared prefix contains a relative URL: ${unsafe[0]}`);
  return { shared, remainders: styles.map((style) => style.slice(commonLength)) };
}
