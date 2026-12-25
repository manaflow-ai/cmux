// Shared top-level CSS block splitter and selective PostCSS runner for build scripts & CSS invariant tests.
import postcss from "postcss";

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
 * Splits `css` into top-level blocks/statements (delimited at brace depth 0 by `}` or `;`),
 * respecting `/* ... *\/` comments, top-level backslash escapes (e.g. Tailwind v4 arbitrary
 * selectors `\{`, `\}`, `\;`), quoted strings with backslash escapes, and quoted/unquoted
 * `url(...)` with comments and escapes. Returns `null` on malformed nesting or unclosed
 * quotes/comments so callers can fail-safe fall back to full PostCSS parsing.
 */
export function splitTopLevelCssBlocks(css) {
  const chunks = [];
  let start = 0;
  let depth = 0;
  let quote = 0;
  const len = css.length;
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
      i += 1;
      continue;
    }
    if (ch === 47 && css.charCodeAt(i + 1) === 42) {
      const end = css.indexOf("*/", i + 2);
      if (end < 0) return null;
      i = end + 1;
      continue;
    }
    if (ch === 34 || ch === 39) {
      quote = ch;
      continue;
    }
    if ((ch === 117 || ch === 85) && isUrlStart(css, i)) {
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
        chunks.push(css.slice(start, i + 1));
        start = i + 1;
      }
    } else if (ch === 59 && depth === 0) {
      chunks.push(css.slice(start, i + 1));
      start = i + 1;
    }
  }
  if (depth !== 0 || quote !== 0) return null;
  if (start < len) chunks.push(css.slice(start));
  return chunks;
}

const KNOWN_GATE_PLUGINS = new Set(["cmux-focus-ring-gate", "cmux-key-list-subjects", "cmux-split-has-lists"]);

function pluginMatcher(plugins) {
  let hasFocusRing = false;
  let hasKeyList = false;
  let hasSplitHas = false;
  if (!Array.isArray(plugins) || plugins.length === 0) return null;
  for (const plugin of plugins) {
    if (typeof plugin !== "object" || plugin === null || !KNOWN_GATE_PLUGINS.has(plugin.postcssPlugin)) return null;
    if (plugin.postcssPlugin === "cmux-focus-ring-gate") hasFocusRing = true;
    else if (plugin.postcssPlugin === "cmux-key-list-subjects") hasKeyList = true;
    else if (plugin.postcssPlugin === "cmux-split-has-lists") hasSplitHas = true;
  }
  return (text) =>
    (hasFocusRing && text.includes(":focus-visible")) ||
    (hasKeyList && (text.includes(":is(") || text.includes(":where("))) ||
    (hasSplitHas && text.includes(":has("));
}

function uniqueSeparatorRule(css) {
  let name = "__cmux_gate_sep__";
  let suffix = 0;
  while (css.includes(name)) {
    suffix += 1;
    name = `__cmux_gate_sep_${suffix}__`;
  }
  return `.${name}{}`;
}

/**
 * Runs `plugins` (from postcss.config.mjs) over `css` synchronously, skipping PostCSS on top-level
 * blocks that cannot match any active known cmux PostCSS plugin and batching all matching runs into
 * a single PostCSS pass separated by a collision-free sentinel rule. Falls back to full PostCSS if
 * an unrecognized plugin is present or block splitting sees malformed syntax.
 */
export function gateCssSync(css, plugins, from) {
  const processor = postcss(plugins);
  const matches = pluginMatcher(plugins);
  if (!matches) return processor.process(css, { from, map: false }).css;

  const chunks = splitTopLevelCssBlocks(css);
  if (!chunks) return processor.process(css, { from, map: false }).css;
  if (!matches(css)) return css;

  const parts = [];
  const batched = [];
  let pending = "";
  let pendingStart = 0;
  let offset = 0;
  const flush = () => {
    const slot = batched.length;
    batched.push({ text: pending, hasPreceding: pendingStart > 0 });
    parts.push({ slot });
    pending = "";
  };
  for (const chunk of chunks) {
    if (matches(chunk)) {
      if (!pending) pendingStart = offset;
      pending += chunk;
    } else {
      if (pending) flush();
      parts.push({ raw: chunk });
    }
    offset += chunk.length;
  }
  if (pending) flush();
  if (batched.length === 0) return css;

  const marker = uniqueSeparatorRule(css);
  const prefix = batched[0].hasPreceding ? marker : "";
  const combined = prefix + batched.map((entry) => entry.text).join(marker);
  const processed = processor.process(combined, { from, map: false }).css;
  if (prefix && !processed.startsWith(marker)) return processor.process(css, { from, map: false }).css;
  const body = prefix ? processed.slice(marker.length) : processed;
  const splitOut = body.split(marker);
  if (splitOut.length !== batched.length) return processor.process(css, { from, map: false }).css;

  let out = "";
  for (const part of parts) out += part.raw !== undefined ? part.raw : splitOut[part.slot];
  return out;
}
