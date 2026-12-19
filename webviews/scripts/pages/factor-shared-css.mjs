import postcss from "postcss";

function topLevelEndOffsets(css) {
  const offsets = new Set();
  for (const node of postcss.parse(css).nodes) {
    const end = node.source?.end?.offset;
    if (typeof end === "number") offsets.add(end);
  }
  return offsets;
}

/**
 * Factors only bytes that are identical in every stylesheet and end at a top-level PostCSS node.
 * A character-prefix check alone can cut through an @media/@layer block or a quoted value.
 */
export function factorSharedCss(styles) {
  if (!styles.length) throw new Error("Pages CSS has no stylesheets");
  const first = styles[0];
  let maxLength = first.length;
  for (let i = 1; i < styles.length; i += 1) {
    if (styles[i].length < maxLength) maxLength = styles[i].length;
  }
  let commonLength = 0;
  outer: while (commonLength < maxLength) {
    const code = first.charCodeAt(commonLength);
    for (let i = 1; i < styles.length; i += 1) {
      if (styles[i].charCodeAt(commonLength) !== code) break outer;
    }
    commonLength += 1;
  }

  // All stylesheets share the exact byte prefix [0, commonLength). Parsing `first` once locates
  // every complete top-level node ending at or before commonLength. Because CSS top-level nodes
  // close left-to-right at `}`, `;`, or `*/`, an offset strictly before commonLength (or closed by
  // a delimiter at commonLength) is guaranteed to be the same boundary in every stylesheet; only
  // a non-delimited EOF node at first.length === commonLength needs verifying against the others.
  const firstBoundaries = topLevelEndOffsets(first);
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
