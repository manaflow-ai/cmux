// Shared zoom/pan math and SVG preparation for the diagram lightbox in agent chat (DiagramViewer)
// and the Markdown page (DiagramLightbox).

export const DIAGRAM_MIN_SCALE = 1;
export const DIAGRAM_MAX_SCALE = 8;
/** Zoom multiplier per toolbar button click or +/- keypress. */
export const DIAGRAM_STEP = 1.5;
/** Scale jumped to by double-clicking a fitted diagram. */
export const DIAGRAM_DOUBLE_CLICK_SCALE = 2;

export type DiagramView = { scale: number; x: number; y: number };
export const DIAGRAM_FIT: DiagramView = { scale: 1, x: 0, y: 0 };

/**
 * `view` zoomed to `scale` about `point` (relative to the stage center), keeping the content under
 * `point` stationary. Returning to `DIAGRAM_MIN_SCALE` re-centers the diagram.
 */
export function zoomDiagramAbout(view: DiagramView, scale: number, point: { x: number; y: number }): DiagramView {
  const next = Math.min(DIAGRAM_MAX_SCALE, Math.max(DIAGRAM_MIN_SCALE, scale));
  if (next === DIAGRAM_MIN_SCALE) return DIAGRAM_FIT;
  const ratio = next / view.scale;
  return {
    scale: next,
    x: point.x - (point.x - view.x) * ratio,
    y: point.y - (point.y - view.y) * ratio,
  };
}

const VIEWBOX_SPLIT_RE = /[\s,]+/;
const REGEX_ESCAPE_RE = /[.*+?^${}()|[\]\\]/g;
const URL_REF_RE = /url\(\s*(["']?)#([^)"'\s]+)\1\s*\)/g;

/** Parses positive width and height from an SVG viewBox string (`minX minY width height`). */
export function parseViewBoxSize(viewBox: string | null): { width: number; height: number } | null {
  if (!viewBox) return null;
  const parts = viewBox.trim().split(VIEWBOX_SPLIT_RE);
  if (parts.length !== 4) return null;
  const x = Number(parts[0]);
  const y = Number(parts[1]);
  const width = Number(parts[2]);
  const height = Number(parts[3]);
  if (!Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(width) || !Number.isFinite(height)) return null;
  return width > 0 && height > 0 ? { width, height } : null;
}

function escapeRegExp(text: string): string {
  return text.replace(REGEX_ESCAPE_RE, "\\$&");
}

function rewriteUrlReferences(value: string, idMap: ReadonlyMap<string, string>): string {
  if (!value.includes("url(") || !value.includes("#")) return value;
  return value.replace(URL_REF_RE, (match, quote: string, id: string) => {
    const renamed = idMap.get(id);
    return renamed ? `url(${quote}#${renamed}${quote})` : match;
  });
}

const SIMPLE_SVG_ID_RE = /^[\w-]+$/;
const STYLE_ID_SELECTOR_RE = /#([\w-]+)/g;

function rewriteStyleIds(css: string, idMap: ReadonlyMap<string, string>): string {
  let updated = rewriteUrlReferences(css, idMap);
  if (idMap.size === 0 || !updated.includes("#")) return updated;
  // Mermaid 11 scopes its <style> rules with `#<svg-id> ...`. Rewrite all standard word/hyphen IDs
  // in a single pass without compiling O(N) RegExp objects; fall back only for IDs with special chars.
  let allSimple = true;
  for (const oldId of idMap.keys()) {
    if (!SIMPLE_SVG_ID_RE.test(oldId)) {
      allSimple = false;
      break;
    }
  }
  if (allSimple) {
    return updated.replace(STYLE_ID_SELECTOR_RE, (match, id: string) => {
      const renamed = idMap.get(id);
      return renamed !== undefined ? `#${renamed}` : match;
    });
  }
  for (const [oldId, newId] of idMap) {
    if (!updated.includes(`#${oldId}`)) continue;
    updated = updated.replace(new RegExp(`#${escapeRegExp(oldId)}(?![\\w-])`, "g"), `#${newId}`);
  }
  return updated;
}

/**
 * Clones a rendered diagram SVG for display inside a zoom lightbox:
 * - Prefixes every `id` and rewrites `url(#...)`, `href="#..."`, `xlink:href="#..."`, and `<style>`
 *   selectors so markers, clipPaths, and styles never collide with the original SVG in the document.
 * - Normalizes intrinsic `width`/`height` from `viewBox` and clears cramped inline sizing styles so
 *   the diagram expands cleanly inside the lightbox stage while keeping crisp vector aspect ratio.
 */
export function prepareDiagramSvg(source: SVGSVGElement, prefix: string): SVGSVGElement {
  const clone = source.cloneNode(true) as SVGSVGElement;
  const descendants = clone.querySelectorAll("*");
  const idMap = new Map<string, string>();
  const registerId = (element: Element) => {
    const id = element.getAttribute("id");
    if (!id) return;
    const renamed = `${prefix}${id}`;
    idMap.set(id, renamed);
    element.setAttribute("id", renamed);
  };
  registerId(clone);
  for (let i = 0; i < descendants.length; i += 1) registerId(descendants[i]!);
  if (idMap.size > 0) {
    const rewriteElement = (element: Element) => {
      const attrs = element.attributes;
      for (let a = 0; a < attrs.length; a += 1) {
        const attribute = attrs[a]!;
        const name = attribute.name.toLowerCase();
        const value = attribute.value;
        if ((name === "href" || name === "xlink:href") && value.startsWith("#")) {
          const renamed = idMap.get(value.slice(1));
          if (renamed) element.setAttribute(attribute.name, `#${renamed}`);
        } else if (value.includes("url(") && value.includes("#")) {
          const rewritten = rewriteUrlReferences(value, idMap);
          if (rewritten !== value) element.setAttribute(attribute.name, rewritten);
        }
      }
      if (element.localName.toLowerCase() === "style" && element.textContent) {
        element.textContent = rewriteStyleIds(element.textContent, idMap);
      }
    };
    rewriteElement(clone);
    for (let i = 0; i < descendants.length; i += 1) rewriteElement(descendants[i]!);
  }
  const viewBox = parseViewBoxSize(clone.getAttribute("viewBox"));
  if (viewBox) {
    clone.setAttribute("width", String(viewBox.width));
    clone.setAttribute("height", String(viewBox.height));
    clone.style.aspectRatio = `${viewBox.width} / ${viewBox.height}`;
  }
  clone.style.removeProperty("max-width");
  clone.style.removeProperty("width");
  clone.style.removeProperty("height");
  return clone;
}
