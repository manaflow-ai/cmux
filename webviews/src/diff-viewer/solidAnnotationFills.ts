// The diff's selection and annotation wash as one even fill (Lucas, 2026-12-04: one even fill, the
// colour of the chat's selection). Pierre tints a changed word over its line's tint, so a translucent
// fill shows two strengths across a selection that starts in a changed word. The fills here are
// opaque and the chat's own: the selection fit to the page as the chat fits it to its page
// (ui/adaptiveSelection.ts), and the annotation wash laid on the page. pierre-options.ts reads them
// inside Pierre's shadow roots.
import { observeRootAttributes } from "../ui/rootAttributeObserver";
import type { RGBA } from "../backdrop";
import { SELECTION_BASE } from "../ui/adaptiveSelection";
import { fitHighlightOn, HIGHLIGHT_FLOORS, highlightCss, over, resolveCssColor } from "../ui/highlightContrast";

/** The opaque selection fill (`::selection` in Pierre's rows). */
export const SOLID_SELECTION = "--cv-diff-selection-solid";
/** The opaque annotation wash (`::highlight(cmux-response-annotation)` in Pierre's rows). */
export const SOLID_WASH = "--cv-diff-annotation-solid";

const unit = (color: RGBA) => ({ r: color.r / 255, g: color.g / 255, b: color.b / 255 });

/** Both fills as CSS on `page` (channels 0..255): the selection `base` fit to the page for `ink`, the
 *  annotation `wash` laid on the page. Each is opaque, so no tint under it shows through. */
export function solidFills(page: RGBA, base: RGBA, ink: RGBA, wash: RGBA): { selection: string; wash: string } {
  const under = unit(page);
  return {
    selection: highlightCss(fitHighlightOn(base, [under], unit(ink), HIGHLIGHT_FLOORS.selection).fill),
    wash: highlightCss(over(wash, under)),
  };
}

const ROOT_ATTRS = ["style", "class"] as const;

function applyVar(style: CSSStyleDeclaration, name: string, value: string): void {
  if (style.getPropertyValue(name) === value) return;
  if (value) style.setProperty(name, value);
  else style.removeProperty(name);
}

function paint(doc: Document): void {
  const style = doc.documentElement.style;
  const page = resolveCssColor(doc, "var(--cmux-diff-solid-bg)");
  const base = page && resolveCssColor(doc, SELECTION_BASE);
  const ink = page && resolveCssColor(doc, "var(--cmux-diff-fg)");
  const wash = page && resolveCssColor(doc, "var(--cv-annotation-highlight)");
  const fills = page && base && ink && wash ? solidFills(page, base, ink, wash) : undefined;
  applyVar(style, SOLID_SELECTION, fills?.selection ?? "");
  applyVar(style, SOLID_WASH, fills?.wash ?? "");
}

/** Keeps both fills current (a theme change sets the root's style) until the returned stop runs. */
export function followSolidAnnotationFills(doc: Document): () => void {
  paint(doc);
  const stop = observeRootAttributes(doc, ROOT_ATTRS, () => paint(doc));
  return () => {
    stop();
    doc.documentElement.style.removeProperty(SOLID_SELECTION);
    doc.documentElement.style.removeProperty(SOLID_WASH);
  };
}
