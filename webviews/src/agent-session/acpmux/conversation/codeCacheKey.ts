// The key a finished code card's highlight is kept under in the pane's worker pool (highlightPool.ts,
// Pierre's `fileCache`). Pierre keeps a file's highlighted lines only when the file names a `cacheKey`,
// and reads them back only by it: with none, a card that scrolled out and back in (its row let go by the
// virtual transcript and built again) highlighted its code again in the worker, and drew plain lines
// until that came back (Leo, 2026-11-29: "i scroll up, i scroll down, stuff disappears and reappears").
// The key is the card's content, so a card mounted again anywhere finds it: its language, its length and
// two independent 32-bit hashes of its text (64 bits and the length to collide, with a wrong card's
// colors as the cost). A fence still arriving has none: each chunk would push a finished card out.

/// FNV-1a over UTF-16 code units, from `seed`.
function fnv1a(text: string, seed: number): number {
  let hash = seed >>> 0;
  for (let at = 0; at < text.length; at += 1) {
    hash ^= text.charCodeAt(at);
    hash = Math.imul(hash, 0x01000193);
  }
  return hash >>> 0;
}

/// The cache key for `code` highlighted as `lang`, or undefined for a fence still arriving.
export function codeCacheKey(code: string, lang: string, open = false): string | undefined {
  if (open) return undefined;
  return `code:${lang}:${code.length}:${fnv1a(code, 0x811c9dc5).toString(36)}:${fnv1a(code, 0x9e3779b9).toString(36)}`;
}
