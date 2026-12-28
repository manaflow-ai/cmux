import { registerHiddenCacheTrimmer } from "./hiddenStringCache";

export type KaTeX = typeof import("katex").default;
const CACHE_LIMIT = 500;
export const MATH_CACHE_MAX_KEY_CHARS = 8_192;
export const MATH_CACHE_MAX_TOTAL_CHARS = 512_000;
/// Typeset TeX by mode and source. A transcript draws the same expressions again on every
/// render of a streaming reply and on scroll; KaTeX runs once per expression.
const cache = new Map<string, string | null>();
let cacheChars = 0;

registerHiddenCacheTrimmer(() => {
  const dropped = cache.size;
  if (dropped === 0) return 0;
  cache.clear();
  cacheChars = 0;
  return dropped;
});

/**
 * KaTeX HTML for `tex`, or null when it does not parse or KaTeX (`loaded`, from useKaTeX) has not
 * loaded. KaTeX is an argument, not read from the module, so a memoized call (the React Compiler
 * caches it by its inputs) runs again when KaTeX arrives.
 */
export function typesetTeX(loaded: KaTeX | null, tex: string, display: boolean): string | null {
  if (!loaded) return null;
  const cacheable = tex.length <= MATH_CACHE_MAX_KEY_CHARS;
  const key = cacheable ? `${display ? "D" : "I"}${tex}` : "";
  if (cacheable) {
    const hit = cache.get(key);
    if (hit !== undefined) {
      cache.delete(key);
      cache.set(key, hit);
      return hit;
    }
  }
  let html: string | null;
  try {
    html = loaded.renderToString(tex, {
      displayMode: display,
      output: "htmlAndMathml",
      throwOnError: true,
      strict: "ignore",
      trust: false,
      // A reply cannot make a huge box or expand macros forever.
      maxSize: 50,
      maxExpand: 500,
    });
  } catch {
    html = null;
  }
  if (cacheable) {
    const entryChars = key.length + (html?.length ?? 0);
    if (entryChars <= MATH_CACHE_MAX_TOTAL_CHARS) {
      cache.set(key, html);
      cacheChars += entryChars;
      while (cache.size > CACHE_LIMIT || (cache.size > 1 && cacheChars > MATH_CACHE_MAX_TOTAL_CHARS)) {
        const oldest = cache.entries().next().value;
        if (oldest === undefined) break;
        cache.delete(oldest[0]);
        cacheChars = Math.max(0, cacheChars - (oldest[0].length + (oldest[1]?.length ?? 0)));
      }
    }
  }
  return html;
}
