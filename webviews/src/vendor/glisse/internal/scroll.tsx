// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { type ReactNode, type RefObject, useEffect } from "react";
import { boxUnits } from "./lens";
import { container, svg } from "./svg";

/** How far past the edge, in px, until the backdrop under it is as soft as it gets (WebKit). */
const REACH = 24;
/** The blur at the very top, as a standard deviation: this much of the band's depth, and never past the most. */
const PER = 0.25;
const MOST = 12;
// One blur laid over the last, from the least to the most: each is of the
// picture itself, this much of the blur at the top, and takes the band down
// to where it ends, fading out over its lowest part, so the blur lessens all
// the way down to none at the band's foot. (Each of the picture, not of the
// blur before it: a filter works out again whatever is read twice, and each
// would be read by the next both to blur it and to lay over it.)
const STAGES: [share: number, end: number][] = [
  [0.15, 1],
  [0.34, 0.8],
  [0.6, 0.6],
  [1, 0.4],
];

// How much of the picture a blur takes, down the band, as the alpha of a
// picture a filter can read. A bitmap, which is drawn once and then only
// stretched: one written as SVG is drawn again, at its new size, on every
// frame the view's size changes, as it does beside a sidebar sliding away.
const ramps = new Map<number, string>();
/** `up` is the same turned over, for a band at the foot. */
function ramp(end: number, up = false): string {
  const key = up ? -end : end;
  let url = ramps.get(key);
  if (url === undefined) {
    const canvas = document.createElement("canvas");
    canvas.width = 1;
    canvas.height = 64;
    const context = canvas.getContext("2d");
    if (!context) return "";
    const fade = up ? context.createLinearGradient(0, canvas.height, 0, 0) : context.createLinearGradient(0, 0, 0, canvas.height);
    fade.addColorStop(Math.max(0, end - 0.4), "#000");
    fade.addColorStop(end, "transparent");
    context.fillStyle = fade;
    context.fillRect(0, 0, 1, canvas.height);
    url = canvas.toDataURL();
    ramps.set(key, url);
  }
  return url;
}

let made = 0;

// Glass is see-through, so there's nothing behind the text for a blurred
// backdrop to cover it with: the blurred copy is drawn over the sharp one,
// which shows on through it. So the text itself is blurred, by a filter that
// blurs it more the nearer the top it is. The filter never changes while its
// view scrolls, which a browser can draw without stopping.
export function soften(id: string, foot = false): { filter: SVGElement; fit(band: number, width: number, under?: number, height?: number): void } {
  const filter = svg("filter", { id, x: 0, y: 0, width: "100%", height: "100%", "color-interpolation-filters": "sRGB" });
  // One band: the blurs over it, and what's left of the picture outside it.
  // Everything but its last step is worked out over the band alone.
  const band = (from: string, up: boolean) => {
    const name = up ? "foot" : "";
    const parts: SVGElement[] = [];
    const blurs: SVGElement[] = [];
    const boxed = (kind: string, attributes: Record<string, string | number>) => {
      const part = svg(kind, { x: 0, y: 0, ...attributes });
      parts.push(part);
      return part;
    };
    let last = "SourceGraphic";
    STAGES.forEach(([, end], at) => {
      const blur = boxed("feGaussianBlur", { in: "SourceGraphic", stdDeviation: 0, result: `${name}blurred${at}` });
      blurs.push(blur);
      filter.append(
        boxed("feImage", { href: ramp(end, up), preserveAspectRatio: "none", result: `${name}ramp${at}` }),
        blur,
        boxed("feComposite", { in: `${name}blurred${at}`, in2: `${name}ramp${at}`, operator: "in", result: `${name}more${at}` }),
        boxed("feComposite", { in: last, in2: `${name}ramp${at}`, operator: "out", result: `${name}less${at}` }),
        boxed("feComposite", { in: `${name}more${at}`, in2: `${name}less${at}`, operator: "arithmetic", k1: 0, k2: 1, k3: 1, k4: 0, result: `${name}soft${at}` }),
      );
      last = `${name}soft${at}`;
    });
    filter.append(
      boxed("feFlood", { "flood-color": "#000", result: `${name}band` }),
      svg("feComposite", { in: from, in2: `${name}band`, operator: "out", result: `${name}sharp` }),
      svg("feComposite", { in: last, in2: `${name}sharp`, operator: "arithmetic", k1: 0, k2: 1, k3: 1, k4: 0, result: `${name}done` }),
    );
    return (depth: number, width: number, y: number) => {
      for (const part of parts) {
        part.setAttribute("y", String(y));
        part.setAttribute("width", String(width));
        part.setAttribute("height", String(depth));
      }
      const most = Math.min(MOST, depth * PER);
      blurs.forEach((blur, at) => blur.setAttribute("stdDeviation", String(Math.round(most * STAGES[at]![0] * 100) / 100)));
    };
  };
  const top = band("SourceGraphic", false);
  // What lies over its foot softens what's under it the same way, turned over.
  const bottom = foot ? band("done", true) : undefined;
  return {
    filter,
    fit(depth, width, under = 0, height = 0) {
      top(depth, width, 0);
      bottom?.(under, width, Math.max(0, height - under));
    },
  };
}

/**
 * Softens what a scroll view holds as it passes under what lies over its
 * top, and keeps its scroller clear of that: blurred and faded more the
 * nearer the top it is, and by nothing at the foot of what lies over it,
 * with no line where it ends, as macOS and iOS draw it. Under a `bar` that's
 * down the bar's depth, and with a `foot` the same is done under what lies
 * over its bottom. Rendered after the view, inside the `.lg-scroll` around
 * it.
 */
export function ScrollEdges({ view, bar = false, foot = false }: { view: RefObject<HTMLElement | null>; bar?: boolean; foot?: boolean }): ReactNode {
  useEffect(() => {
    const element = view.current;
    const around = element?.parentElement;
    const edge = around?.querySelector<HTMLElement>(":scope > .lg-scroll-edge");
    const below = foot ? around?.querySelector<HTMLElement>(":scope > .lg-scroll-edge[data-foot]") : null;
    const scroller = around?.querySelector<HTMLElement>(":scope > .lg-scroller");
    const length = scroller?.firstElementChild as HTMLElement | null | undefined;
    if (!element || !around || !edge || !scroller || !length) return;
    // WebKit blurs a backdrop all the way down to the page, which covers the
    // text, and draws a filter on HTML too slowly to scroll under.
    const within = boxUnits() ? undefined : soften(`lg-scroll-${++made}`, foot);
    if (within) container().append(within.filter);
    let state = "";
    let under = "";
    let over = "";
    // How far it scrolls, measured with the rest.
    let most = 0;

    // The scroller is a scroll view of its own, as long for its height as the
    // view is for its own: the browser draws it, and each follows the other.
    // How far the view goes for each px the scroller does, measured when either is sized: nothing is laid out during a scroll.
    let by = 1;
    const follow = () => {
      const to = element.scrollTop / by;
      if (Math.abs(scroller.scrollTop - to) >= 1) scroller.scrollTop = to;
    };
    const lead = () => {
      const to = scroller.scrollTop * by;
      if (Math.abs(element.scrollTop - to) > by + 0.5) element.scrollTop = to;
    };

    const scrolled = () => {
      const top = element.scrollTop;
      const next = within ? String(top >= 1) : String(Math.round(Math.min(1, Math.max(0, top / REACH)) * 100) / 100);
      if (next !== under) {
        under = next;
        if (!within) around.style.setProperty("--lg-edge-top", next);
        if (top >= 1 || (!within && top > 0)) around.dataset.under = "";
        else delete around.dataset.under;
      }
      if (below && !within) {
        const left = most - top;
        const rest = String(Math.round(Math.min(1, Math.max(0, left / REACH)) * 100) / 100);
        if (rest !== over) {
          over = rest;
          around.style.setProperty("--lg-edge-bottom", rest);
          if (left > 0) around.dataset.over = "";
          else delete around.dataset.over;
        }
      }
      follow();
    };

    const read = () => {
      const scrolls = element.scrollHeight > element.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(element).overflowY);
      const band = scrolls ? parseFloat(getComputedStyle(edge).height) || 0 : 0;
      const beneath = scrolls && below ? parseFloat(getComputedStyle(below).height) || 0 : 0;
      const width = around.clientWidth;
      const next = scrolls ? `${band} ${beneath} ${width} ${element.scrollHeight} ${element.clientHeight}` : "";
      if (next === state) return;
      state = next;
      if (scrolls) {
        // Each is set only when it changes: set again at every width of a view
        // being resized, they'd have the page laid out twice a frame.
        const soften = within ? "filter" : "backdrop";
        if (around.dataset.soften !== soften) around.dataset.soften = soften;
        // A scroller that takes room (not one drawn over what scrolls) takes it from the view.
        const gutter = `${scroller.offsetWidth - scroller.clientWidth}px`;
        if (around.style.getPropertyValue("--lg-scroll-gutter") !== gutter) around.style.setProperty("--lg-scroll-gutter", gutter);
        const tall = `${(scroller.clientHeight * element.scrollHeight) / element.clientHeight}px`;
        if (length.style.height !== tall) length.style.height = tall;
        by = (element.scrollHeight - element.clientHeight) / (scroller.scrollHeight - scroller.clientHeight || 1) || 1;
        most = element.scrollHeight - element.clientHeight;
        over = "";
        scrolled();
      } else {
        delete around.dataset.soften;
      }
      if (!within) return;
      // On for as long as there's anything to scroll, so nothing is laid out again during a scroll.
      if (band > 0) {
        within.fit(band, width, beneath, around.clientHeight);
        around.style.filter = `url(#${within.filter.id})`;
      } else {
        around.style.removeProperty("filter");
      }
    };

    read();
    scrolled();
    element.addEventListener("scroll", scrolled, { passive: true });
    scroller.addEventListener("scroll", lead, { passive: true });
    const sized = typeof ResizeObserver === "undefined" ? undefined : new ResizeObserver(read);
    const watch = () => {
      if (!sized) return;
      sized.disconnect();
      sized.observe(element);
      for (const child of element.children) sized.observe(child);
    };
    watch();
    const changed = sized && typeof MutationObserver !== "undefined" ? new MutationObserver(watch) : undefined;
    changed?.observe(element, { childList: true });
    // A sheet lets what it holds scroll only at its tallest, which it marks on its panel.
    const freed = typeof MutationObserver !== "undefined" ? new MutationObserver(read) : undefined;
    if (around.parentElement) freed?.observe(around.parentElement, { attributes: true, attributeFilter: ["data-top"] });

    return () => {
      element.removeEventListener("scroll", scrolled);
      scroller.removeEventListener("scroll", lead);
      sized?.disconnect();
      changed?.disconnect();
      freed?.disconnect();
      within?.filter.remove();
      around.style.removeProperty("--lg-edge-top");
      around.style.removeProperty("--lg-edge-bottom");
      around.style.removeProperty("--lg-scroll-gutter");
      around.style.removeProperty("filter");
      delete around.dataset.soften;
      delete around.dataset.under;
      delete around.dataset.over;
    };
  }, [view, bar, foot]);

  return (
    <>
      <div className="lg-scroll-edge" data-bar={bar ? "" : undefined} aria-hidden="true">
        <i />
        <i />
        <i />
        <i />
      </div>
      {foot ? (
        <div className="lg-scroll-edge" data-foot="" aria-hidden="true">
          <i />
          <i />
          <i />
          <i />
        </div>
      ) : null}
      <div className="lg-scroller" aria-hidden="true" tabIndex={-1}>
        <i />
      </div>
    </>
  );
}
