import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
// The prompt's words on the composer controls' centre line, at every density (cmux#51039; the person,
// 2026-11-22: "can we make sure that the text in the input box is vertically centered perfectly. make
// sure that this is the case for all density types as well").
//
// composerLocation.css centres the prompt's line box on +, Stop and the mic, then drops it by
// `--acpmux-text-drop` so the words' ink, not their line box, sits there. Its fallback (the font size
// over 14) is exact at 14 px, but the engine rounds a font's ascent and descent to whole pixels, so at
// the other densities' sizes the capitals' middle landed up to half a pixel low. This measures, in the
// engine that draws the prompt, where its font puts the baseline in one line of its line height, and
// writes the drop that puts the middle of the cap height on the line box's centre, which is the
// controls' centre. test/hat-composer-icon-grid.test.ts measures it.

const PROPERTY = "--acpmux-text-drop";

/// How far to drop a line box so the middle of its capitals sits on its centre: `baseline` is the
/// baseline's distance from the line box's top, `capHeight` the font's capital height.
export function capCenterDrop({
  lineHeight,
  baseline,
  capHeight,
}: {
  lineHeight: number;
  baseline: number;
  capHeight: number;
}): number {
  return lineHeight / 2 - (baseline - capHeight / 2);
}

/** Keeps `--acpmux-text-drop` on the grid box around `field` centring its words; returns the cleanup. */
export function followTextCenter(field: HTMLElement): (() => void) | undefined {
  const box = field.closest<HTMLElement>(".acpmux-composer-box[data-composer-grid]");
  const doc = field.ownerDocument;
  const view = doc.defaultView;
  if (!box || !view || typeof ResizeObserver !== "function") return undefined;
  let last = "";
  // The font and line height the drop was last measured for. The drop depends on those alone, and the field
  // resizes on nearly every key (its line box grows with the draft), so a resize that keeps them keeps the drop:
  // re-probing each time built a canvas and a probe line in the key's frame and forced a layout there (0.27 ms a
  // key in composer-typing.bench.ts's L0 profile), and the probe's append and removal in the box made
  // followActionsWidth (composerScrollLane.ts) read its actions' box in the same frame. A web font arriving
  // changes the metrics without changing either, so it measures again whatever they read (`fresh`).
  let measuredFor = "";
  let disposed = false;
  let pending = false;
  let pendingFresh = false;
  const planMeasure = (
    fresh = false,
  ): { font: string; lineHeightCss: string; lineHeight: number; key: string } | undefined => {
    if (disposed || !field.isConnected) return undefined;
    if (isPageHidden(doc)) {
      pending = true;
      if (fresh) pendingFresh = true;
      return undefined;
    }
    pending = false;
    pendingFresh = false;
    // The words' own element: the editor inside the field when there is one.
    const text = field.querySelector<HTMLElement>("[contenteditable]") ?? field;
    const style = view.getComputedStyle(text);
    const lineHeight = Number.parseFloat(style.lineHeight);
    if (!Number.isFinite(lineHeight)) return undefined;
    const font = `${style.fontStyle} ${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
    const key = `${font}/${style.lineHeight}`;
    if (!fresh && key === measuredFor && box.style.getPropertyValue(PROPERTY) === last) return undefined;
    return { font, lineHeightCss: style.lineHeight, lineHeight, key };
  };
  const applyMeasure = (plan: { font: string; lineHeightCss: string; lineHeight: number; key: string }) => {
    if (disposed || !field.isConnected) return;
    const context = doc.createElement("canvas").getContext("2d");
    if (!context) return;
    context.font = plan.font;
    const capHeight = context.measureText("H").actualBoundingBoxAscent;
    if (!(capHeight > 0)) return;
    // One line of the prompt's font and line height, out of sight; a zero-size box on its baseline.
    const line = doc.createElement("div");
    line.setAttribute("aria-hidden", "true");
    line.style.cssText = `position:absolute;left:0;top:0;visibility:hidden;pointer-events:none;white-space:pre;margin:0;padding:0;border:0;font:${plan.font};line-height:${plan.lineHeightCss};`;
    const mark = doc.createElement("span");
    mark.style.cssText = "display:inline-block;width:0;height:0;vertical-align:baseline;";
    line.append("H", mark);
    box.append(line);
    const baseline = mark.getBoundingClientRect().top - line.getBoundingClientRect().top;
    line.remove();
    const drop = capCenterDrop({ lineHeight: plan.lineHeight, baseline, capHeight });
    if (!Number.isFinite(drop)) return;
    const value = `${drop.toFixed(3)}px`;
    measuredFor = plan.key;
    if (value === last && box.style.getPropertyValue(PROPERTY) === value) return;
    last = value;
    box.style.setProperty(PROPERTY, value);
  };
  const measure = (fresh = false) => {
    const plan = planMeasure(fresh);
    if (plan) applyMeasure(plan);
  };
  // A density or text size change resizes the field (its line height is its height); a web font
  // arriving changes the metrics without one. Phase 1 only checks computed font/line-height; if it
  // changed, the DOM probe and CSS variable write run in Phase 2 after sibling reads finish.
  const resized = (): (() => void) | undefined => {
    const plan = planMeasure(false);
    if (!plan) return undefined;
    return () => applyMeasure(plan);
  };
  const remeasure = () => measure(true);
  const stopResize = observeElementResize(field, resized);
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (!hidden && pending) {
      const wasFresh = pendingFresh;
      pending = false;
      pendingFresh = false;
      measure(wasFresh);
    }
  }, doc);
  const fonts = doc.fonts;
  fonts?.addEventListener?.("loadingdone", remeasure);
  void fonts?.ready?.then(remeasure);
  view.addEventListener("cmux-ui-scale-change", remeasure);
  measure();
  return () => {
    disposed = true;
    stopResize();
    stopVisibility();
    fonts?.removeEventListener?.("loadingdone", remeasure);
    view.removeEventListener("cmux-ui-scale-change", remeasure);
    box.style.removeProperty(PROPERTY);
  };
}
