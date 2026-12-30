// SCROLLBARS-THIN: every scrollbar is thin and shows only while its element scrolls, whatever the macOS "Show scroll bars" setting (Leo 2026-10-12: "never a
// permanent gray track").
//
// "Automatically"/"When scrolling" already give WebKit overlay scrollers. For "Always" WebKit draws a legacy bar with a gray track; the host sets `data-scrollers="overlay" | "legacy"` on <html> (WebTheme.swift) and `SCROLLER_ROOT_CSS` draws a thin themed thumb on no track, shown while the element scrolls (`data-cmux-scrolling`, set by `installScrollingMarks` or `markScrolling`) or is dragged. Pages never style scrollbars themselves (`scrollbar-width`, `scrollbar-color`, `::-webkit-scrollbar`) or use `overflow: scroll`; scripts/cmux-next/check-scrollbars.sh enforces that.
//
// The agent chat's transcript and composer draw a shown scroller (`SHOWN_SCROLLER_ATTRIBUTE`): lane always reserved, thumb fading in while it scrolls and out at rest under `SCROLLER_FADE_ATTRIBUTE` (Lawrence 2026-10-23, msg 11494: "auto-fades away"). The composer's also carries `MINIMAL_SCROLLER_ATTRIBUTE`: track inset clear of the box's corner and controls, no thumb while its box settles (Leo 2026-11-22: "the thumb only
// appears when it's relevant INSTEAD OF ALWAYS SHOWING UP").
//
// Hover never shows a thumb (Leo 2026-11-22: "when hovering your mouse to the sidebar, do you want
// to see the thumb? claude code, you dont see it... unless you scroll first. hovering only doesnt
// show."). A thumb shows only while scrolling plus `SCROLLING_HIDE_MS`, while dragged, or where drawn at rest by design. A shown thumb stays and widens while the pointer is over its scrollbar lane (`NEAR_ATTRIBUTE`, `installScrollerProximity`); a hidden one stays hidden. The lane is exactly where the engine takes a press, so the thumb widens only where a press grabs it (Lawrence 2026-11-20, msg 42498: "it is
// possible for me to hover close, and for the width to change, but after i mousedown and drag, it
// fails to scroll").
//
// A resize handle (`RESIZE_HANDLE_ATTRIBUTE`) always beats an overlapping scrollbar lane: the pointer over it never marks a scroller near, and the handle stacks above the lane.
//
// Libraries with their own scrollers (Monaco, @pierre/diffs, @pierre/trees) follow the same rule: hidden at rest and on hover, shown while scrolling.

import { motionToken } from "./ui/motion/motionTokens";
import { observeRootAttributes } from "./ui/rootAttributeObserver";
import { observeElementsResize } from "./ui/sharedResizeObserver";
import { isPageHidden } from "./ui/visibleInterval";
export type ScrollerStyle = "overlay" | "legacy";

/** On a scrolling element until `SCROLLING_HIDE_MS` after its last scroll. */
export const SCROLLING_ATTRIBUTE = "data-cmux-scrolling";
/** On a scrolling element with a hidden scrollbar: no reveal or fade timer. */
export const HIDDEN_SCROLLER_ATTRIBUTE = "data-cmux-hidden-scroller";
/** How long a scroller stays after the last scroll step (AppKit's overlay fade starts about here). */
export const SCROLLING_HIDE_MS = 800;

/**
 * On a scroller whose thin thumb stays drawn whenever content overflows, whatever the macOS
 * setting: the agent chat's transcript (Leo 2026-10-21: "SCROLLBAR IT SHOULD SHOW").
 * Its rules follow the legacy ones in `SCROLLER_ROOT_CSS`; the `:root` prefix outranks them. The lane is always reserved (`overflow-y: scroll`, no track, no thumb when content fits), so nothing reflows. Ink is `--cmux-shown-scroller-ink`: under `SCROLLER_FADE_ATTRIBUTE` none at rest, full while scrolling, stepped by `followShownScrollerFade`.
 */
export const SHOWN_SCROLLER_ATTRIBUTE = "data-cmux-shown-scroller";
/** On `<html>` when shown scrollers fade out at rest (set by the agent pane on each host theme push, acpmux paneTheme.ts `applyPaneTheme`). */
export const SCROLLER_FADE_ATTRIBUTE = "data-cmux-scroller-fade";
/** A shown scroller's full ink, percent of the text color (`--cmux-scroller-thumb`'s). */
const SHOWN_INK = 38;
/** A shown scroller's ink with the pointer near its bar (`--cmux-scroller-thumb-near`'s). */
const SHOWN_NEAR_INK = 55;
/// A fade out runs a third longer than its duration property (already after ui.animationSpeed,
/// Reduce Motion; 0 stays 0): the pane's 180 ms becomes 240 ms, so the fade is seen (Leo 2026-10-29).
const FADE_OUT_STRETCH = 4 / 3;
/// Under Reduce Motion the host zeroes only its move step and keeps its crossfades (theme.ts
/// applyAgentTheme): a fade out then runs this many fade-in steps (120 ms in: 240 ms out), so the
/// thumb still fades instead of vanishing. With animations off the fade in is 0 too, and so is this.
const REDUCED_FADE_OUT_STEPS = 2;

/** The fade out's duration in ms (`--cmux-scroller-fade-out`, stretched), or under Reduce Motion
    the crossfade's (`REDUCED_FADE_OUT_STEPS` of `--cmux-scroller-fade-in`). */
function fadeOutMs(element: Element): number {
  const out = durationMs(element, "--cmux-scroller-fade-out");
  if (out > 0) return out * FADE_OUT_STRETCH;
  return durationMs(element, "--cmux-scroller-fade-in") * REDUCED_FADE_OUT_STEPS;
}

/**
 * The custom properties a thumb is drawn from: ink (`property`, percent) in full and near, and progress to the near look (`nearProperty`, 0 to 1: border 2 px to `--cmux-scroller-near-border`, sideways colour toward `--cmux-scroller-thumb-near`).
 */
export type ScrollerInk = { property: string; full: number; near: number; nearProperty: string };

/** The transcript's shown scroller's (`SHOWN_SCROLLER_ATTRIBUTE`). */
export const SHOWN_INK_PROPERTIES: ScrollerInk = {
  property: "--cmux-shown-scroller-ink",
  full: SHOWN_INK,
  near: SHOWN_NEAR_INK,
  nearProperty: "--cmux-shown-scroller-near",
};

/**
 * A sideways scroller's thumb ink (wide table, Shell block), percent of thumb colour.
 * `followShownScrollerFade(box, SIDEWAYS_INK)` fades it instead of switching in one frame (user 2026-11-08: "this table thing
 * needs better animation on appear/disappear"). Near the pointer its colour moves toward `--cmux-sideways-near`.
 */
export const SIDEWAYS_INK: ScrollerInk = {
  property: "--cmux-sideways-ink",
  full: 100,
  near: 100,
  nearProperty: "--cmux-sideways-near",
};

/**
 * How a thumb takes the pointer near its bar (`NEAR_ATTRIBUTE`). `fade`: fades to near ink and widens over the fade duration, and back. `thin`: same fade, staying as thin as when scrolling. `instant`: near look in one frame (the stylesheet's near rule).
 */
export type ScrollerNearMotion = "fade" | "thin" | "instant";

/** A duration custom property's value in ms (`120ms`, `0.18s`); 0 if unset or invalid. */
function durationMs(element: Element, property: string): number {
  const value = motionToken(element, property, element.ownerDocument);
  const match = /^(\d*\.?\d+)(ms|s)$/.exec(value);
  if (!match) return 0;
  return Number(match[1]) * (match[2] === "s" ? 1000 : 1);
}

/**
 * Fades `element`'s shown thumb in on scroll and out after (`SCROLLING_ATTRIBUTE`, under `SCROLLER_FADE_ATTRIBUTE`), and to its near look while the pointer is near and back (`NEAR_ATTRIBUTE`), over `--cmux-scroller-fade-in`/`--cmux-scroller-fade-out` (0 or unset: at once). Ink and near step once per frame from script: WebKit restyles scrollbar parts only when the element's style is re-resolved, never on CSS transition steps. Between fades the stylesheet applies (Leo 2026-11-20: "the thumb needs to look better when i do stuff").
 * Returns the stop function.
 */
export function followShownScrollerFade(
  element: HTMLElement,
  ink: ScrollerInk = SHOWN_INK_PROPERTIES,
  nearMotion: ScrollerNearMotion = "fade",
): () => void {
  const { property: INK_PROPERTY, nearProperty: NEAR_PROPERTY, full } = ink;
  const view = element.ownerDocument.defaultView;
  // A view with no frames (stubs only requestAnimationFrame, say) runs no fade.
  if (
    !view?.MutationObserver ||
    typeof view.requestAnimationFrame !== "function" ||
    typeof view.cancelAnimationFrame !== "function"
  )
    return () => {};
  const root = element.ownerDocument.documentElement;
  // The thin look keeps the scrolling border near the pointer, on the shown thumb's own
  // property: the shared one is inherited by every inner scroller.
  if (nearMotion === "thin") element.style.setProperty("--cmux-shown-scroller-near-border", "2px");
  type Look = { ink: number; near: number };
  /// The stylesheet's current look for `element`: none at rest under the fade, else full, near look while near.
  const resting = (): Look => {
    if (element.hasAttribute(NEAR_ATTRIBUTE)) return { ink: ink.near, near: 1 };
    return {
      ink: root.hasAttribute(SCROLLER_FADE_ATTRIBUTE) && !element.hasAttribute(SCROLLING_ATTRIBUTE) ? 0 : full,
      near: 0,
    };
  };
  /// The look drawn now; a fade starts from it.
  let drawn = resting();
  let target = drawn;
  let frame = 0;
  let lastInkText = "";
  let lastNearText = "";
  const writeInk = (inkValue: number) => {
    const text = `${inkValue.toFixed(2)}%`;
    if (text === lastInkText) return;
    lastInkText = text;
    element.style.setProperty(INK_PROPERTY, text);
  };
  const writeNear = (nearValue: number) => {
    const text = nearValue.toFixed(3);
    if (text === lastNearText) return;
    lastNearText = text;
    element.style.setProperty(NEAR_PROPERTY, text);
  };
  const settle = () => {
    view.cancelAnimationFrame(frame);
    frame = 0;
    drawn = target = resting();
    if (lastInkText !== "") {
      lastInkText = "";
      element.style.removeProperty(INK_PROPERTY);
    }
    if (lastNearText !== "") {
      lastNearText = "";
      element.style.removeProperty(NEAR_PROPERTY);
    }
  };
  const fade = () => {
    const to = resting();
    // Each scroll step re-marks the element; a fade already headed there runs on.
    if (to.ink === target.ink && to.near === target.near) return;
    // Hidden pages skip multi-frame rAF fade loops and settle straight to resting stylesheet state.
    if (isPageHidden(element.ownerDocument)) return settle();
    // `instant` switches at once; inline ink from a scroll fade would beat the stylesheet's near look.
    if (nearMotion === "instant" && (to.near === 1 || target.near === 1)) return settle();
    target = to;
    const from = drawn;
    // In when ink rises (or the thumb widens), else out.
    const rising = to.ink !== from.ink ? to.ink > from.ink : to.near > from.near;
    const ms = rising ? durationMs(element, "--cmux-scroller-fade-in") : fadeOutMs(element);
    view.cancelAnimationFrame(frame);
    frame = 0;
    if (ms <= 0) return settle();
    const animatesInk = to.ink !== from.ink;
    const animatesNear = to.near !== from.near;
    // The fade's first frame draws where it starts. Left to the stylesheet, the frame the mark came in (or
    // went) painted the end look, then the first step drew the start again: full ink, none, then rising.
    // Leo, 2026-12-08: "the scroll thumb flickers intermittently".
    // Pin both starting values inline once before rAF steps begin so stylesheet resting rules
    // cannot bleed through on the non-animating channel during a fade (e.g. near-fade / near-thin),
    // while `step()` only updates whichever channel actually animates.
    writeInk(from.ink);
    writeNear(from.near);
    // Use the frames' own clock: frame time can differ from performance.now (inspector-slowed animations), which left the fade stuck at its first step.
    let start: number | undefined;
    const step = (now: number) => {
      frame = 0;
      if (isPageHidden(element.ownerDocument)) return settle();
      start ??= now;
      const t = Math.min(1, Math.max(0, (now - start) / ms));
      if (t >= 1) return settle();
      // Fade in eases out like the pane's other fades (--agent-ease-out). Fade out eases in-out: eased out, most ink went in the first half and the thumb seemed to vanish (Leo 2026-10-29: "the scroll thumb should fade instead of disappearing
      // instantly").
      const eased = rising ? 1 - (1 - t) * (1 - t) : t * t * (3 - 2 * t);
      drawn = { ink: from.ink + (to.ink - from.ink) * eased, near: from.near + (to.near - from.near) * eased };
      if (animatesInk) writeInk(drawn.ink);
      if (animatesNear) writeNear(drawn.near);
      frame = view.requestAnimationFrame(step);
    };
    frame = view.requestAnimationFrame(step);
  };
  const marks = new view.MutationObserver(fade);
  marks.observe(element, { attributes: true, attributeFilter: [SCROLLING_ATTRIBUTE, NEAR_ATTRIBUTE] });
  const stopFadeSetting = observeRootAttributes(element.ownerDocument, [SCROLLER_FADE_ATTRIBUTE], fade);
  return () => {
    marks.disconnect();
    stopFadeSetting();
    settle();
    if (nearMotion === "thin") element.style.removeProperty("--cmux-shown-scroller-near-border");
  };
}

/** The host's answer; a page without a host (tests, dev server) gets overlay. */
export function scrollerStyle(root: Element | null = globalThis.document?.documentElement ?? null): ScrollerStyle {
  return root?.getAttribute("data-scrollers") === "legacy" ? "legacy" : "overlay";
}

/** Calls `onChange` when the host changes the style. Returns the stop function. */
export function onScrollerStyleChange(onChange: (style: ScrollerStyle) => void, root: Element): () => void {
  let last = scrollerStyle(root);
  const check = () => {
    const next = scrollerStyle(root);
    if (next === last) return;
    last = next;
    onChange(next);
  };
  if (root === root.ownerDocument?.documentElement) {
    return observeRootAttributes(root.ownerDocument, ["data-scrollers"], check);
  }
  const view = root.ownerDocument.defaultView;
  if (!view?.MutationObserver) return () => {};
  const observer = new view.MutationObserver(check);
  observer.observe(root, { attributes: true, attributeFilter: ["data-scrollers"] });
  return () => observer.disconnect();
}

export interface ScrollTimers {
  set(callback: () => void, ms: number): unknown;
  clear(handle: unknown): void;
}

const defaultTimers: ScrollTimers = {
  set: (callback, ms) => setTimeout(callback, ms),
  clear: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>),
};

type PendingScrollMark =
  | {
      kind: "trailing";
      handle: ReturnType<typeof setTimeout> | undefined;
      due: number;
      armedFor: number;
      fire: () => void;
    }
  | {
      kind: "custom";
      handle: unknown;
    };

const pending = new WeakMap<Element, PendingScrollMark>();

/** Marks `element` scrolling now; clears `SCROLLING_HIDE_MS` after the last call. */
export function markScrolling(element: Element, timers: ScrollTimers = defaultTimers): void {
  const previous = pending.get(element);
  if (element.hasAttribute(HIDDEN_SCROLLER_ATTRIBUTE)) {
    if (previous !== undefined) {
      if (previous.kind === "trailing") {
        if (previous.handle !== undefined) clearTimeout(previous.handle);
      } else {
        timers.clear(previous.handle);
      }
      pending.delete(element);
    }
    element.removeAttribute(SCROLLING_ATTRIBUTE);
    return;
  }
  // Set once per scroll: each set restyles the scroller and wakes every observer (Session Info's body took one per frame).
  if (!element.hasAttribute(SCROLLING_ATTRIBUTE)) element.setAttribute(SCROLLING_ATTRIBUTE, "");
  // Default production timers use a trailing deadline: 120Hz wheel+scroll bursts only bump `due`
  // in O(1) with zero clearTimeout/setTimeout churn, rescheduling once on early wakeup.
  if (timers === defaultTimers) {
    const due = Date.now() + SCROLLING_HIDE_MS;
    if (previous?.kind === "trailing") {
      previous.due = due;
      if (previous.handle !== undefined && previous.armedFor <= due) return;
      if (previous.handle !== undefined) clearTimeout(previous.handle);
      previous.armedFor = due;
      previous.handle = setTimeout(previous.fire, SCROLLING_HIDE_MS);
      return;
    }
    if (previous !== undefined) defaultTimers.clear(previous.handle);
    const entry: Extract<PendingScrollMark, { kind: "trailing" }> = {
      kind: "trailing",
      handle: undefined,
      due,
      armedFor: due,
      fire: () => {
        entry.handle = undefined;
        entry.armedFor = Number.POSITIVE_INFINITY;
        if (pending.get(element) !== entry) return;
        if (element.hasAttribute(HIDDEN_SCROLLER_ATTRIBUTE)) {
          pending.delete(element);
          element.removeAttribute(SCROLLING_ATTRIBUTE);
          return;
        }
        const left = entry.due - Date.now();
        if (left > 0) {
          entry.armedFor = entry.due;
          entry.handle = setTimeout(entry.fire, left);
          return;
        }
        pending.delete(element);
        element.removeAttribute(SCROLLING_ATTRIBUTE);
      },
    };
    entry.handle = setTimeout(entry.fire, SCROLLING_HIDE_MS);
    pending.set(element, entry);
    return;
  }
  if (previous !== undefined) {
    if (previous.kind === "trailing") {
      if (previous.handle !== undefined) clearTimeout(previous.handle);
    } else {
      timers.clear(previous.handle);
    }
  }
  pending.set(element, {
    kind: "custom",
    handle: timers.set(() => {
      pending.delete(element);
      element.removeAttribute(SCROLLING_ATTRIBUTE);
    }, SCROLLING_HIDE_MS),
  });
}

/** Drops `element`'s scrolling mark now (a scroll its own motion made, not the reader's: composer/fieldGrowth.ts). */
export function unmarkScrolling(element: Element, timers: ScrollTimers = defaultTimers): void {
  const previous = pending.get(element);
  if (previous !== undefined) {
    if (previous.kind === "trailing") {
      if (previous.handle !== undefined) clearTimeout(previous.handle);
    } else {
      timers.clear(previous.handle);
    }
    pending.delete(element);
  }
  if (element.hasAttribute(SCROLLING_ATTRIBUTE)) element.removeAttribute(SCROLLING_ATTRIBUTE);
}

// Check computed overflow BEFORE scrollHeight/clientHeight: reading layout geometry first forces
// synchronous layout on every non-scrolling ancestor in `composedPath()` (20-40 nodes per 120Hz wheel tick).
function scrolls(element: Element, dx: number, dy: number): boolean {
  const view = element.ownerDocument.defaultView;
  const style = view?.getComputedStyle(element);
  if (!style) return false;
  const can = (value: string) => value === "auto" || value === "scroll" || value === "overlay";
  const canY = dy !== 0 && can(style.overflowY);
  const canX = dx !== 0 && can(style.overflowX);
  if (!canY && !canX) return false;
  return (canY && element.scrollHeight > element.clientHeight) || (canX && element.scrollWidth > element.clientWidth);
}

/**
 * The element a wheel event scrolls: the first on its composed path (through shadow roots) that overflows on the wheel's axis.
 */
export function wheelTarget(event: Pick<WheelEvent, "composedPath" | "deltaX" | "deltaY">): Element | null {
  for (const node of event.composedPath()) {
    const element = node as Element;
    // Check property presence (`in`) instead of `typeof element.scrollHeight`: reading `scrollHeight`
    // forces synchronous layout on every non-scrolling ancestor in the composed path at 120Hz.
    if (!element || typeof element.getAttribute !== "function" || !("scrollHeight" in element)) continue;
    if (scrolls(element, event.deltaX, event.deltaY)) return element;
  }
  return null;
}

const installed = new WeakSet<Document>();

/** The user's last wheel, key or button in a document: time (ms, `now()`), target, `path` (composed, innermost first), event `type`, and `key` for a key. */
export type UserInput = {
  at: number;
  target: EventTarget | null;
  path?: readonly EventTarget[];
  type?: string;
  key?: string;
};

/** The user's last input in each document. */
const lastUserInput = new WeakMap<Document, UserInput>();

/** The last-scrolled element per document (<html> for the page's own scroller). */
const lastScrolled = new WeakMap<Document, Element>();

/** The element that scrolled last in `document`, however it scrolled; null before any scroll or `installScrollingMarks`. A reload keeps its position (pages/shared/pageHealth.ts). */
export function lastScrolledElement(document: Document): Element | null {
  return lastScrolled.get(document) ?? null;
}

/** Keys that explicitly page or jump a text input's scroll position (never ordinary typing). */
const EXPLICIT_SCROLL_KEYS = new Set(["PageUp", "PageDown", "Home", "End"]);

/** Keys that scroll the page wherever focus is (outside a text field). "Spacebar" is an older engine's " ". */
const SCROLLING_KEYS = new Set([
  "PageUp",
  "PageDown",
  "Home",
  "End",
  "ArrowUp",
  "ArrowDown",
  "ArrowLeft",
  "ArrowRight",
  " ",
  "Spacebar",
]);

function editable(node: Node): boolean {
  const element = node as HTMLElement;
  return element.tagName === "INPUT" || element.tagName === "TEXTAREA" || element.isContentEditable === true;
}

/** Whether a key on `node` is the control's own and scrolls nothing: Space presses a button, a select takes arrows. */
function control(node: Node, key: string): boolean {
  const element = node as HTMLElement;
  if (element.tagName === "SELECT") return true;
  return (
    (key === " " || key === "Spacebar") && (element.tagName === "BUTTON" || element.getAttribute?.("role") === "button")
  );
}

/** Whether `input` can have scrolled `element`: aimed inside it, or a scrolling key outside a text field. A key or button aimed elsewhere (Enter in a composer, click on Send) leaves scrolling to the page. */
function reaches(input: UserInput, element: Element): boolean {
  const target = (input.path?.[0] ?? input.target) as Node | null;
  if (!target || typeof target.nodeType !== "number") return true;
  // Shadow-root content isn't contained by the scroller around its host; the host, further out on the composed path, is.
  for (const node of input.path ?? [target])
    if ((node as Node).nodeType === 1 && element.contains(node as Node)) return true;
  // Tab moves focus, even from a text field, and the page scrolls the new item into view.
  if (input.key === "Tab") return true;
  return input.key !== undefined && SCROLLING_KEYS.has(input.key) && !editable(target) && !control(target, input.key);
}

/**
 * Whether a scroll on `element` is the user's. Within `SCROLLING_HIDE_MS` of a wheel, key or button: when that input could have scrolled it (`reaches`); a send's scroll after Enter or a click on Send is the page's and must not flash the thumb (Leo 2026-11-07: "the thumb scroll sidebar thing, like, kind of flashes for a second"). Otherwise: yes on an ordinary scroller, never on one whose thumb is shown or fades by script (`SHOWN_SCROLLER_ATTRIBUTE`, `MINIMAL_SCROLLER_ATTRIBUTE`), where it is the page following rows or the caret (Leo 2026-10-21: it never flashes as rows arrive).
 */
export function isUserScroll(element: Element, lastInput: UserInput | undefined, now: number): boolean {
  // A box moving to a height its content fits scrolls only to hold its text in place (composer/fieldGrowth.ts
  // `holdBottom`): the motion's, never the reader's, though the key that grew it was aimed inside it. Marked, it
  // outlived the motion by SCROLLING_HIDE_MS and the thumb faded in on a field a rounding pixel over its box (Leo,
  // 2026-12-08: "the scroll thumb flickers intermittently").
  if (element.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)) return false;
  // Scroll-only thumb fields (the annotation comment input: Leo, 2026-12-15) never flash a thumb
  // on mount, focus, hover, click or typing auto-scroll; only an explicit scroll inside the field
  // (wheel/trackpad or PageUp/PageDown/Home/End) reveals it.
  if (element.hasAttribute(SCROLL_ONLY_THUMB_ATTRIBUTE)) {
    if (lastInput === undefined || now - lastInput.at > SCROLLING_HIDE_MS) return false;
    if (!reaches(lastInput, element)) return false;
    if (lastInput.type === "wheel") return true;
    return lastInput.type === "keydown" && lastInput.key !== undefined && EXPLICIT_SCROLL_KEYS.has(lastInput.key);
  }
  if (lastInput !== undefined && now - lastInput.at <= SCROLLING_HIDE_MS) return reaches(lastInput, element);
  return !element.hasAttribute(SHOWN_SCROLLER_ATTRIBUTE) && !element.hasAttribute(MINIMAL_SCROLLER_ATTRIBUTE);
}

/**
 * Marks each element a wheel scrolls, and every element that scrolls any way (keys, track click, find, code), <html> for the page's own scroller. Passive capture listeners, one each per document: scroll events neither bubble nor cross shadow roots; wheel events do. Idempotent.
 */
export function installScrollingMarks(document: Document, timers: ScrollTimers = defaultTimers): void {
  if (installed.has(document)) return;
  installed.add(document);
  const now = () => document.defaultView?.performance.now() ?? Date.now();
  // Coalesce repeated 120Hz wheel lookups over the same target and scroll axis within one gesture window:
  // walking 20+ composedPath ancestors with getComputedStyle on every 8.3ms tick only refreshes the 800ms timer.
  let cachedWheel: { target: EventTarget | null; axis: number; scroller: Element | null; at: number } | undefined;
  document.addEventListener(
    "wheel",
    (event) => {
      const wheel = event as WheelEvent;
      const t = now();
      const axis = (wheel.deltaY !== 0 ? 1 : 0) | (wheel.deltaX !== 0 ? 2 : 0);
      let target: Element | null;
      if (
        cachedWheel &&
        cachedWheel.axis === axis &&
        t - cachedWheel.at < 200 &&
        (cachedWheel.target === wheel.target
          ? cachedWheel.scroller === null ||
            (cachedWheel.scroller.isConnected && cachedWheel.scroller.hasAttribute(SCROLLING_ATTRIBUTE))
          : cachedWheel.scroller !== null &&
            cachedWheel.scroller.isConnected &&
            cachedWheel.scroller.hasAttribute(SCROLLING_ATTRIBUTE) &&
            lastScrolled.get(document) === cachedWheel.scroller &&
            typeof (wheel.target as Node | null)?.nodeType === "number" &&
            cachedWheel.scroller.contains(wheel.target as Node))
      ) {
        target = cachedWheel.scroller;
        cachedWheel.at = t;
      } else {
        target = wheelTarget(wheel);
        cachedWheel = { target: wheel.target, axis, scroller: target, at: t };
      }
      if (target) markScrolling(target, timers);
    },
    { capture: true, passive: true },
  );
  const input = (event: Event) =>
    lastUserInput.set(document, {
      at: now(),
      target: event.target,
      path: event.composedPath?.(),
      type: event.type,
      key: event.type === "keydown" ? (event as KeyboardEvent).key : undefined,
    });
  for (const type of ["wheel", "keydown", "pointerdown"])
    document.addEventListener(type, input, { capture: true, passive: true });
  document.addEventListener(
    "scroll",
    (event) => {
      const target = event.target;
      if (target === document) lastScrolled.set(document, document.documentElement);
      else if (target && "setAttribute" in target) lastScrolled.set(document, target as Element);
      // The page's own scroller is <html>, under the same rule.
      if (target === document) {
        if (isUserScroll(document.documentElement, lastUserInput.get(document), now()))
          markScrolling(document.documentElement, timers);
      } else if (
        target &&
        "setAttribute" in target &&
        isUserScroll(target as Element, lastUserInput.get(document), now())
      )
        markScrolling(target as Element, timers);
    },
    { capture: true, passive: true },
  );
}

/** On a shown thumb (`thumbShown`) while the pointer is over its scrollbar lane (`scrollbarLane`): it stays and widens like a macOS overlay scroller (Lawrence
2026-10-23, msg 11494: "grows bigger on near-hover so it's easier to grab"), exactly where a press grabs it (Lawrence 2026-11-20, msg 42498). Never set on a hidden thumb (Leo 2026-11-22). */
export const NEAR_ATTRIBUTE = "data-cmux-scroller-near";

/**
 * On every resize handle and splitter band (SplitEdge, Session Info's edge, model menu grips, composer hat rim, Home's divider, diff viewer files edge, Markdown table column grip). The one marker: `RESIZE_HANDLE_SELECTOR` in script, `RESIZE_HANDLE_CSS` in style. Spread `RESIZE_HANDLE_PROPS` on the element.
 */
export const RESIZE_HANDLE_ATTRIBUTE = "data-cmux-resize-handle";
export const RESIZE_HANDLE_SELECTOR = `[${RESIZE_HANDLE_ATTRIBUTE}]`;
export const RESIZE_HANDLE_PROPS = { [RESIZE_HANDLE_ATTRIBUTE]: "" } as const;

/**
 * Handle beats scrollbar: a handle stacks one layer above raised content (`--cmux-resize-handle-layer`), so over a scroller's lane the engine hit-tests the handle and a press anywhere across the band resizes. A shown handle must never be `pointer-events: none` (its `::after` line may be). The `:root` prefix outranks a component's `z-index` on the handle's class; an id rule (diff viewer files edge, z-index 3) keeps its higher layer. Things over a handle (the hat's tuck over the rim) take `calc(var(--cmux-resize-handle-layer) + 1)`.
 */
export const RESIZE_HANDLE_CSS = `
:root {
  --cmux-resize-handle-layer: calc(var(--layer-raised, 1) + 1);
}
:root ${RESIZE_HANDLE_SELECTOR} {
  z-index: var(--cmux-resize-handle-layer);
}
`;

/** Whether `node` is a resize handle (an event's path holds every element it is inside). */
function inResizeHandle(node: EventTarget): boolean {
  const element = node as Element;
  if (typeof element.hasAttribute === "function") return element.hasAttribute(RESIZE_HANDLE_ATTRIBUTE);
  return typeof element.matches === "function" && element.matches(RESIZE_HANDLE_SELECTOR);
}

function thumbShownWithFade(element: Element, fade: boolean): boolean {
  if (element.hasAttribute(SCROLLING_ATTRIBUTE)) return true;
  if (element.hasAttribute(MINIMAL_SCROLLER_ATTRIBUTE) && element.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE))
    return false;
  if (fade) return false;
  return element.hasAttribute(SHOWN_SCROLLER_ATTRIBUTE) || element.hasAttribute(SIDEWAYS_ATTRIBUTE);
}

/**
 * Whether `element`'s thumb is drawn now, so the pointer near its lane may hold and widen it: it
 * is scrolling (`SCROLLING_ATTRIBUTE`) or drawn at rest by design (a shown or sideways scroller,
 * the composer's minimal one unless settling, while the page has no scrollbar fade).
 */
export function thumbShown(element: Element): boolean {
  return thumbShownWithFade(element, element.ownerDocument.documentElement.hasAttribute(SCROLLER_FADE_ATTRIBUTE));
}

type Box = { left: number; right: number; top: number; bottom: number };

const EMPTY_BOX: Box = { left: 0, right: 0, top: 0, bottom: 0 };

type CachedLaneBox = {
  inside: Box;
  rectWidth: number;
  rectHeight: number;
  laneY: number;
  laneX: number;
  scrollableY: boolean;
  scrollableX: boolean;
  roInitialized: boolean;
  outsideVerified: boolean;
};

/** `element`'s border widths in px from an already-read computed style (its scrollbars sit inside them). */
function bordersFromStyle(style: CSSStyleDeclaration | undefined): Box {
  if (!style) return EMPTY_BOX;
  return {
    left: Number.parseFloat(style.borderLeftWidth) || 0,
    right: Number.parseFloat(style.borderRightWidth) || 0,
    top: Number.parseFloat(style.borderTopWidth) || 0,
    bottom: Number.parseFloat(style.borderBottomWidth) || 0,
  };
}

/** `element`'s border widths in px (its scrollbars sit inside them). */
function borders(element: Element): Box {
  return bordersFromStyle(element.ownerDocument.defaultView?.getComputedStyle(element));
}

function scrollbarLaneWithBorders(element: Element, axis: "x" | "y", border: Box | undefined): number {
  const document = element.ownerDocument;
  const view = document.defaultView;
  const box = element as HTMLElement;
  if (element === document.documentElement)
    return view
      ? Math.max(0, axis === "y" ? view.innerWidth - box.clientWidth : view.innerHeight - box.clientHeight)
      : 0;
  const b = border ?? borders(element);
  return Math.max(
    0,
    axis === "y"
      ? box.offsetWidth - box.clientWidth - b.left - b.right
      : box.offsetHeight - box.clientHeight - b.top - b.bottom,
  );
}

/**
 * Thickness in px of `element`'s own scrollbar on `axis` (`y`: width, `x`: height): the lane the
 * engine draws and hit-tests. 0 for an overlay scrollbar, which takes no layout.
 */
export function scrollbarLane(element: Element, axis: "x" | "y"): number {
  return scrollbarLaneWithBorders(element, axis, undefined);
}

/** Whether `x`, `y` is over the sideways bar of a box whose inside is `rect`: its bottom `lane` px. Half-open. */
export function nearBottomEdge(rect: Box, x: number, y: number, lane: number): boolean {
  return lane > 0 && y < rect.bottom && y >= rect.bottom - lane && x >= rect.left && x < rect.right;
}

/** Whether `x`, `y` is over the vertical bar of a box whose inside is `rect`: its trailing `lane` px. Half-open. */
export function nearTrailingEdge(rect: Box, x: number, y: number, lane: number): boolean {
  return lane > 0 && x < rect.right && x >= rect.right - lane && y >= rect.top && y < rect.bottom;
}

function pointInBox(rect: Box, x: number, y: number): boolean {
  return x >= rect.left && x < rect.right && y >= rect.top && y < rect.bottom;
}

function sameBox(a: Box, b: Box): boolean {
  return a.left === b.left && a.right === b.right && a.top === b.top && a.bottom === b.bottom;
}

function isScrollableOverflow(value: string, root: boolean): boolean {
  return root ? value !== "hidden" && value !== "clip" : value === "auto" || value === "scroll" || value === "overlay";
}

function measureLaneBox(element: Element): CachedLaneBox | null {
  // Avoid invoking the `scrollHeight` getter before checking computed overflow style.
  if (!element || typeof element.getBoundingClientRect !== "function" || !("scrollHeight" in element)) return null;
  const document = element.ownerDocument;
  const view = document.defaultView;
  const style = view?.getComputedStyle(element);
  if (!style) return null;
  const isRoot = element === document.documentElement;
  const scrollableY = isScrollableOverflow(style.overflowY, isRoot);
  const scrollableX = isScrollableOverflow(style.overflowX, isRoot);
  if (!scrollableY && !scrollableX) {
    return {
      inside: EMPTY_BOX,
      rectWidth: -1,
      rectHeight: -1,
      laneY: 0,
      laneX: 0,
      scrollableY: false,
      scrollableX: false,
      roInitialized: false,
      outsideVerified: false,
    };
  }
  let inside: Box;
  let rectWidth: number;
  let rectHeight: number;
  let border: Box | undefined;
  if (isRoot && view) {
    rectWidth = view.innerWidth;
    rectHeight = view.innerHeight;
    inside = { left: 0, top: 0, right: rectWidth, bottom: rectHeight };
  } else {
    const rect = element.getBoundingClientRect();
    rectWidth = rect.width;
    rectHeight = rect.height;
    border = bordersFromStyle(style);
    inside = {
      left: rect.left + border.left,
      right: rect.right - border.right,
      top: rect.top + border.top,
      bottom: rect.bottom - border.bottom,
    };
  }
  const laneY = scrollableY ? scrollbarLaneWithBorders(element, "y", border) : 0;
  const laneX = scrollableX ? scrollbarLaneWithBorders(element, "x", border) : 0;
  return {
    inside,
    rectWidth,
    rectHeight,
    laneY,
    laneX,
    scrollableY,
    scrollableX,
    roInitialized: false,
    outsideVerified: false,
  };
}

/**
 * Checks whether `(x, y)` lands inside an overflowing scrollbar lane of `element` using a
 * pre-measured `box`. Testing lane bounds before `scrollHeight`/`scrollWidth` ensures pointer
 * sweeps over content never force synchronous layout to measure overflow.
 */
function boxLaneHolds(element: Element, box: CachedLaneBox, x: number, y: number): boolean {
  if (box.laneY > 0 && nearTrailingEdge(box.inside, x, y, box.laneY) && element.scrollHeight > element.clientHeight) {
    return true;
  }
  if (box.laneX > 0 && nearBottomEdge(box.inside, x, y, box.laneX) && element.scrollWidth > element.clientWidth + 0.5) {
    return true;
  }
  return false;
}

/**
 * The scroller the pointer is near: the first element on `path` (composed path, innermost first,
 * shadow roots included, so a diff's code rows count) whose vertical or sideways bar lane
 * (`scrollbarLane`) holds the pointer; the page's scroller is <html>. None over a resize handle
 * (`RESIZE_HANDLE_ATTRIBUTE`), which takes that press.
 */
export function nearScroller(path: readonly EventTarget[], x: number, y: number): Element | null {
  if (path.some(inResizeHandle)) return null;
  for (const node of path) if (laneHolds(node, x, y)) return node as Element;
  return null;
}

/** Whether `node` is a scroller whose vertical or sideways bar lane holds `x`, `y` (one step of `nearScroller`). */
function laneHolds(node: EventTarget, x: number, y: number): boolean {
  const element = node as Element;
  const box = measureLaneBox(element);
  return box !== null && boxLaneHolds(element, box, x, y);
}

/**
 * `nearScroller`'s answer when it is one `markable` accepts, else null, reading only what decides
 * that: each markable element on `path` first (innermost first), and the elements inside it only
 * once its lane holds the pointer (one of theirs that does too comes first in `nearScroller`, so
 * the answer is none). Under a hover sweep over a streaming transcript the pointer's path is a few
 * dozen elements and one markable scroller; reading each one's computed style every frame was the
 * largest single script cost of a hover frame (Leo, paraphrased: hovering and scrolling the rail should stay
 * smooth at 120 Hz even under heavy load).
 */
export function nearMarkable(
  path: readonly EventTarget[],
  x: number,
  y: number,
  markable: (element: Element) => boolean,
): Element | null {
  const markableIndices: number[] = [];
  for (let index = 0; index < path.length; index++) {
    const node = path[index]!;
    if (inResizeHandle(node)) return null;
    if (typeof (node as Element).hasAttribute === "function" && markable(node as Element)) markableIndices.push(index);
  }
  if (markableIndices.length === 0) return null;
  for (let m = 0; m < markableIndices.length; m++) {
    const index = markableIndices[m]!;
    const node = path[index]!;
    if (!laneHolds(node, x, y)) continue;
    for (let inner = 0; inner < index; inner++) {
      const innerNode = path[inner]!;
      if (typeof (innerNode as Element).hasAttribute === "function" && markable(innerNode as Element)) continue;
      if (laneHolds(innerNode, x, y)) return null;
    }
    return node as Element;
  }
  return null;
}

function isStrictDescendant(ancestor: Element, element: Element): boolean {
  if (ancestor === element) return false;
  if (ancestor.contains(element)) return true;
  let root = element.getRootNode?.();
  while (root && "host" in root && root.host) {
    const host = (root as ShadowRoot).host;
    if (host === ancestor || ancestor.contains(host)) return true;
    root = host.getRootNode?.();
  }
  return false;
}

const MAX_OBSERVED_SCROLLERS = 32;
const proximityInstalled = new WeakSet<Document>();

/**
 * Keeps `NEAR_ATTRIBUTE` on the scroller the pointer is near (one per document) while its thumb
 * is shown (`thumbShown`): near a hidden thumb marks nothing; near a marked scroller holds it
 * until the pointer leaves the lane. Read on pointer moves, wheel and scroll (passive capture
 * listeners, coalesced to a frame). Idempotent.
 */
export function installScrollerProximity(document: Document): void {
  const view = document.defaultView;
  if (proximityInstalled.has(document) || !view) return;
  proximityInstalled.add(document);
  let marked: Element | null = null;
  // Last move's path and point (a path read after dispatch is empty), so a scroll under a resting pointer is read against it.
  let pointer: { path: EventTarget[]; x: number; y: number } | null = null;
  // While a button is down (a thumb drag, a selection) the marked scroller stays.
  let held = false;
  let frame = 0;
  const mark = (next: Element | null) => {
    if (next === marked) return;
    marked?.removeAttribute(NEAR_ATTRIBUTE);
    marked = next;
    marked?.setAttribute(NEAR_ATTRIBUTE, "");
  };
  // Per-element scrollbar-lane geometry cache backed by ResizeObserver, window resize, ancestor
  // scroll, and root `data-scrollers` invalidation. Avoids forcing synchronous style+layout on
  // every pointermove frame when the scroller box has not moved or resized and the pointer is
  // outside the 8 px scrollbar lane.
  const laneCache = new WeakMap<Element, CachedLaneBox>();
  const observed = new Set<Element>();
  const ResizeObserverCtor = view.ResizeObserver;
  const ro =
    typeof ResizeObserverCtor === "function"
      ? new ResizeObserverCtor((entries) => {
          for (const entry of entries) {
            const target = entry.target;
            const cached = laneCache.get(target);
            if (!cached) {
              ro?.unobserve(target);
              observed.delete(target);
              continue;
            }
            const borderBox = entry.borderBoxSize?.[0];
            if (!cached.roInitialized && borderBox) {
              const bw = borderBox.inlineSize;
              const bh = borderBox.blockSize;
              if (cached.rectWidth < 0) {
                cached.rectWidth = bw;
                cached.rectHeight = bh;
                cached.roInitialized = true;
                continue;
              }
              if (Math.abs(bw - cached.rectWidth) <= 0.5 && Math.abs(bh - cached.rectHeight) <= 0.5) {
                cached.roInitialized = true;
                continue;
              }
            }
            laneCache.delete(target);
            ro?.unobserve(target);
            observed.delete(target);
          }
        })
      : null;
  const clearLaneCache = () => {
    if (observed.size === 0) return;
    ro?.disconnect();
    for (const el of observed) laneCache.delete(el);
    observed.clear();
  };
  const observeScroller = (element: Element) => {
    if (!ro || observed.has(element)) return;
    if (observed.size >= MAX_OBSERVED_SCROLLERS) {
      for (const el of observed) {
        if (!el.isConnected) {
          ro.unobserve(el);
          laneCache.delete(el);
          observed.delete(el);
        }
      }
      if (observed.size >= MAX_OBSERVED_SCROLLERS) {
        const oldest = observed.values().next().value;
        if (oldest) {
          ro.unobserve(oldest);
          laneCache.delete(oldest);
          observed.delete(oldest);
        }
      }
    }
    observed.add(element);
    ro.observe(element);
  };
  const cachedLaneHolds = (element: Element, x: number, y: number): boolean => {
    if (!ro) {
      const fresh = measureLaneBox(element);
      return fresh !== null && boxLaneHolds(element, fresh, x, y);
    }
    let cached = laneCache.get(element);
    if (cached) {
      // Self-heal if an element shifted on screen without resizing or scrolling (e.g. a sibling
      // banner inserted above a fixed-height card). A position:fixed descendant outside the box
      // verifies once and stops re-measuring.
      if ((cached.scrollableY || cached.scrollableX) && !cached.outsideVerified && !pointInBox(cached.inside, x, y)) {
        const fresh = measureLaneBox(element);
        if (!fresh) return false;
        if (sameBox(fresh.inside, cached.inside) && fresh.laneY === cached.laneY && fresh.laneX === cached.laneX) {
          cached.outsideVerified = true;
        } else {
          fresh.roInitialized = cached.roInitialized;
          cached = fresh;
          laneCache.set(element, cached);
        }
      }
      return boxLaneHolds(element, cached, x, y);
    }
    const fresh = measureLaneBox(element);
    if (!fresh) return false;
    laneCache.set(element, fresh);
    observeScroller(element);
    return boxLaneHolds(element, fresh, x, y);
  };
  if (ro) {
    view.addEventListener("resize", clearLaneCache, { passive: true });
    observeRootAttributes(document, ["data-scrollers"], clearLaneCache);
  }
  // Read after the frame renders, from a task that frame posts, not in the frame callback: a frame
  // callback runs before the frame's own style and layout, so under a streaming transcript (a scroll
  // and new rows every frame) each read recalculated the page's style from script, 177 times in a
  // 4 s hover sweep at 120 records a second. After rendering the reads find it clean. The mark
  // lands one frame later, which a widening thumb does not show. Reuses one MessageChannel per
  // document to avoid per-frame channel allocation/close churn. Without MessageChannel, in the frame.
  let channel: MessageChannel | null = null;
  const afterFrame = (run: () => void) => {
    if (!channel) {
      const Channel = (view as Window & { MessageChannel?: typeof MessageChannel }).MessageChannel;
      if (typeof Channel !== "function") return run();
      channel = new Channel();
      channel.port1.onmessage = () => run();
    }
    channel.port2.postMessage(null);
  };
  // Cheap attribute-only signature of which elements on `pointer.path` currently have a shown thumb.
  // When the pointer is stationary during a 120Hz wheel/scroll fling and `marked === null`, if no
  // element on `pointer.path` changed `thumbShown` since the last evaluation at this exact pointer
  // position, re-running geometry/style reads every frame cannot change the proximity result.
  let lastCheckedPointer: { path: EventTarget[]; x: number; y: number } | null = null;
  let lastHadResizeHandle = false;
  const lastMarkable: Element[] = [];
  const markableIndices: number[] = [];
  const sameMarkable = (path: EventTarget[], fade: boolean): boolean => {
    let matched = 0;
    for (let i = 0; i < path.length; i++) {
      const node = path[i] as Element;
      if (node && typeof node.hasAttribute === "function" && (node === marked || thumbShownWithFade(node, fade))) {
        if (matched >= lastMarkable.length || lastMarkable[matched] !== node) return false;
        matched += 1;
      }
    }
    return matched === lastMarkable.length;
  };
  const near = () => {
    frame = 0;
    if (held || !pointer) return;
    const { path, x, y } = pointer;
    lastCheckedPointer = pointer;
    const fade = document.documentElement.hasAttribute(SCROLLER_FADE_ATTRIBUTE);
    lastMarkable.length = 0;
    markableIndices.length = 0;
    let hasResizeHandle = false;
    for (let i = 0; i < path.length; i++) {
      const node = path[i]!;
      if (inResizeHandle(node)) {
        hasResizeHandle = true;
        break;
      }
      const element = node as Element;
      if (typeof element.hasAttribute === "function" && (element === marked || thumbShownWithFade(element, fade))) {
        lastMarkable.push(element);
        markableIndices.push(i);
      }
    }
    lastHadResizeHandle = hasResizeHandle;
    if (hasResizeHandle || markableIndices.length === 0) {
      mark(null);
      return;
    }
    // Only a marked scroller or one whose thumb shows can be marked (hover alone never shows a
    // hidden thumb; a marked one holds), so only those, and what lies inside one the pointer is
    // near, are read: with neither on the path the answer is none, from attributes alone.
    let next: Element | null = null;
    for (let m = 0; m < markableIndices.length; m++) {
      const index = markableIndices[m]!;
      const element = path[index] as Element;
      if (!cachedLaneHolds(element, x, y)) continue;
      let blockedByInner = false;
      for (let inner = 0; inner < index; inner++) {
        const innerNode = path[inner] as Element;
        if (
          typeof innerNode.hasAttribute === "function" &&
          (innerNode === marked || thumbShownWithFade(innerNode, fade))
        ) {
          continue;
        }
        if (cachedLaneHolds(innerNode, x, y)) {
          blockedByInner = true;
          break;
        }
      }
      next = blockedByInner ? null : element;
      break;
    }
    mark(next);
  };
  const read = () => {
    if (frame || held || !pointer || isPageHidden(document)) return;
    // Nonzero from the request until the read: one read per frame however many events.
    frame = view.requestAnimationFrame(() => afterFrame(near));
  };
  const readOnScroll = (event: Event) => {
    let invalidatedDescendant = false;
    if (event.type === "scroll" && observed.size > 0) {
      const scrollTarget = event.target === document ? document.documentElement : (event.target as Element | null);
      if (scrollTarget && typeof scrollTarget.contains === "function") {
        for (const el of observed) {
          if (isStrictDescendant(scrollTarget, el)) {
            laneCache.delete(el);
            ro?.unobserve(el);
            observed.delete(el);
            // Only defeat the stationary-pointer fast path if the moved descendant lies on `pointer.path`.
            if (pointer && pointer.path.includes(el)) invalidatedDescendant = true;
          }
        }
      }
    }
    if (frame || held || !pointer) return;
    if (
      !invalidatedDescendant &&
      marked === null &&
      lastCheckedPointer === pointer &&
      (lastHadResizeHandle ||
        sameMarkable(pointer.path, document.documentElement.hasAttribute(SCROLLER_FADE_ATTRIBUTE)))
    ) {
      return;
    }
    read();
  };
  document.addEventListener(
    "pointermove",
    (event) => {
      const move = event as PointerEvent;
      const nextHeld = move.buttons !== 0;
      if (held && !nextHeld) clearLaneCache();
      held = nextHeld;
      if (held) return;
      pointer = { path: move.composedPath(), x: move.clientX, y: move.clientY };
      read();
    },
    { capture: true, passive: true },
  );
  document.addEventListener(
    "pointerup",
    () => {
      if (!held) return;
      held = false;
      clearLaneCache();
      read();
    },
    { capture: true, passive: true },
  );
  // After installScrollingMarks' listeners (installScrollers installs them first), so the scrolling mark is set by this frame.
  for (const type of ["wheel", "scroll"])
    document.addEventListener(type, readOnScroll, { capture: true, passive: true });
  const leave = () => {
    pointer = null;
    lastCheckedPointer = null;
    lastHadResizeHandle = false;
    lastMarkable.length = 0;
    clearLaneCache();
    mark(null);
  };
  document.documentElement.addEventListener("pointerleave", leave, { passive: true });
  view.addEventListener("blur", leave);
}

/**
 * Monaco's scrollbar options. Monaco reveals its slider on editor hover; `MONACO_SCROLLER_CSS`
 * hides it for overlay. Its overview ruler border and cursor mark look like a track, so both are off.
 */
export function monacoScrollerOptions(_style: ScrollerStyle): {
  scrollbar: { vertical: "auto" | "visible"; horizontal: "auto" | "visible"; useShadows: boolean };
  overviewRulerBorder: boolean;
  hideCursorInOverviewRuler: boolean;
} {
  // "Always" too: no bar at rest (SCROLLBARS-THIN).
  return {
    scrollbar: { vertical: "auto", horizontal: "auto", useShadows: false },
    overviewRulerBorder: false,
    hideCursorInOverviewRuler: true,
  };
}

/** On a Monaco editor while the pointer is on its scrollbar and a scroll showed the slider: it stays until the pointer leaves, like `NEAR_ATTRIBUTE`. */
export const MONACO_HELD_ATTRIBUTE = "data-cmux-monaco-held";

const MONACO_BAR = ".monaco-scrollable-element > .scrollbar";

/** Holds Monaco's slider under the pointer once a scroll showed it; hover alone marks nothing. */
const monacoHoldInstalled = new WeakSet<Document>();

export function installMonacoThumbHold(document: Document): void {
  if (monacoHoldInstalled.has(document)) return;
  monacoHoldInstalled.add(document);
  const editorOf = (target: EventTarget | null): Element | null =>
    typeof (target as Element | null)?.closest === "function" && (target as Element).closest(MONACO_BAR)
      ? (target as Element).closest(".monaco-editor")
      : null;
  document.addEventListener(
    "pointerover",
    (event) => {
      const editor = editorOf(event.target);
      if (editor?.hasAttribute(SCROLLING_ATTRIBUTE)) editor.setAttribute(MONACO_HELD_ATTRIBUTE, "");
    },
    { capture: true, passive: true },
  );
  document.addEventListener(
    "pointerout",
    (event) => {
      const editor = editorOf(event.target);
      const to = (event as PointerEvent).relatedTarget as Element | null;
      if (editor && !to?.closest?.(MONACO_BAR)) editor.removeAttribute(MONACO_HELD_ATTRIBUTE);
    },
    { capture: true, passive: true },
  );
}

/**
 * Monaco's slider shows only while the editor scrolls (`markScrolling`) or is dragged, never on
 * hover (Leo 2026-11-22: "hovering only doesnt show").
 */
export const MONACO_SCROLLER_CSS = `
.monaco-editor:not([${SCROLLING_ATTRIBUTE}]):not([${MONACO_HELD_ATTRIBUTE}]) .monaco-scrollable-element > .scrollbar > .slider:not(.active) {
  opacity: 0;
  transition: opacity var(--cmux-motion-large);
}
`;

/**
 * On a transcript block's sideways scroller while its lines run past its width (an unwrapped diff,
 * Shell block or call output; conversation/sideways.ts `watchSideways` keeps it current). Such a
 * block keeps its thin thumb at rest, on no track, whatever the macOS setting: a line cut at the
 * edge with nothing at rest to say it scrolls read as clipped (Leo 2026-10-21, ask-d900f5acf9:
 * "doesn't really display properly or even show that there's a horizontal scrollbar"). Under the
 * scrollbar fade (`SCROLLER_FADE_ATTRIBUTE`, the agent pane's default since Lawrence 2026-10-23,
 * msg 11494: "auto-fades away") it fades like every other scroller instead: none at rest (the
 * right-edge fade still says the lines go on), shown while the box scrolls, and wide while the
 * pointer is near its bar (`NEAR_ATTRIBUTE`). The thumb
 * is the root rule's color (`--cmux-scroller-thumb`), in a lane `--cmux-sideways-lane` tall that
 * the block makes room for (conversation.css `--cv-lane`).
 */
export const SIDEWAYS_ATTRIBUTE = "data-cmux-sideways";

/** The thumb's color: the root rule's, or a fallback where root rules are not installed. */
const SIDEWAYS_THUMB = "var(--cmux-scroller-thumb, color-mix(in srgb, currentColor 38%, transparent))";
/** Its colour near the pointer. */
const SIDEWAYS_NEAR_THUMB = "var(--cmux-scroller-thumb-near, color-mix(in srgb, currentColor 55%, transparent))";

/**
 * Appended to every @pierre/diffs `unsafeCSS`. The library's code rows show a horizontal thumb on
 * hover; the first rule overrides that (it must stay, or hover would show it), so it shows only
 * while the row scrolls (`--cmux-scroller-rest` unset: nothing at rest). In a transcript block
 * whose rows run past its edge (`SIDEWAYS_ATTRIBUTE`) it stays at rest, unless the scrollbar fade
 * sets `--cmux-sideways-rest` (inherits into Pierre's shadow root: `SIDEWAYS_SCROLLER_CSS`). Near
 * the pointer it widens and darkens via the rest color, which the library's hover rule reads
 * (that rule outranks a plain near selector).
 */
export const PIERRE_DIFFS_SCROLLER_CSS = `
[data-code]::-webkit-scrollbar-thumb,
:is([data-diff], [data-file]):hover [data-code]::-webkit-scrollbar-thumb {
  background-color: var(--cmux-scroller-rest, transparent);
}
[data-code][${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  background-color: var(--diffs-bg-context);
}
[data-code][${SIDEWAYS_ATTRIBUTE}] {
  --cmux-scroller-rest: var(--cmux-sideways-rest, ${SIDEWAYS_THUMB});
}
[data-code][${SIDEWAYS_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  background-color: ${SIDEWAYS_THUMB};
}
[data-code][${NEAR_ATTRIBUTE}] {
  --cmux-scroller-rest: var(--cmux-scroller-thumb-near, color-mix(in srgb, currentColor 55%, transparent));
}
[data-code][${NEAR_ATTRIBUTE}]::-webkit-scrollbar-thumb,
[data-code][${NEAR_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  border-width: 0;
  background-color: var(--cmux-scroller-rest);
}
`;

/**
 * On a transcript block's own sideways box (Shell body, call output) from creation (its JSX):
 * the engine picks a scroller's kind (overlay or styled) when it makes it, and WebKit keeps it
 * when the style changes later, so `SIDEWAYS_SCROLLER_CSS` must be installed with the page's other rules.
 */
export const SIDEWAYS_SCROLLER_ATTRIBUTE = "data-cmux-sideways-scroller";

/**
 * The page side of `SIDEWAYS_ATTRIBUTE`: a thin thumb on no track, drawn whenever the box has one
 * (`overflow: auto`: only while lines run past it), at rest too; under the scrollbar fade only
 * while scrolling, wide near a shown thumb. `--cmux-sideways-lane` is the lane height. The `:root`
 * prefix outranks the "Always" rule's hidden thumb (`SCROLLER_ROOT_CSS`).
 */
export const SIDEWAYS_SCROLLER_CSS = `
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}][${SIDEWAYS_ATTRIBUTE}] {
  --cmux-sideways-lane: var(--cmux-scroller-size, 8px);
}
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar {
  width: var(--cmux-scroller-size, 8px);
  height: var(--cmux-scroller-size, 8px);
  background: transparent;
}
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-track,
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-track-piece,
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-corner {
  background: transparent;
  border: 0;
  box-shadow: none;
}
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  min-width: 24px;
  border: solid transparent;
  /* As the shown scroller's: 2 px, the near border near the pointer, stepped between by script. */
  border-width: calc(2px - (2px - var(--cmux-scroller-near-border, 1px)) * var(--cmux-sideways-near, 0));
  border-radius: var(--cmux-scroller-size, 8px);
  background: color-mix(
      in srgb,
      color-mix(in srgb, ${SIDEWAYS_NEAR_THUMB} calc(var(--cmux-sideways-near, 0) * 100%), ${SIDEWAYS_THUMB})
        var(--cmux-sideways-ink, 100%),
      transparent
    )
    padding-box;
}
:root[${SCROLLER_FADE_ATTRIBUTE}] {
  --cmux-sideways-rest: transparent;
}
/* Under the scrollbar fade the thumb rests at no ink and has full ink while it scrolls; between
   the two, followShownScrollerFade steps --cmux-sideways-ink inline, once a frame. */
:root[${SCROLLER_FADE_ATTRIBUTE}] [${SIDEWAYS_SCROLLER_ATTRIBUTE}] {
  --cmux-sideways-ink: 0%;
}
:root[${SCROLLER_FADE_ATTRIBUTE}] [${SIDEWAYS_SCROLLER_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}] {
  --cmux-sideways-ink: 100%;
}
/* Near the pointer, once shown (NEAR_ATTRIBUTE is never set on a hidden thumb), it widens and takes
   the near colour, faded there and back by followShownScrollerFade, never in one frame. */
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}][${NEAR_ATTRIBUTE}],
:root[${SCROLLER_FADE_ATTRIBUTE}] [${SIDEWAYS_SCROLLER_ATTRIBUTE}][${NEAR_ATTRIBUTE}] {
  --cmux-sideways-ink: 100%;
  --cmux-sideways-near: 1;
}
:root [${SIDEWAYS_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-thumb:active {
  border-width: var(--cmux-scroller-near-border, 1px);
  background: ${SIDEWAYS_NEAR_THUMB} padding-box;
}
`;

/** Installs `SIDEWAYS_SCROLLER_CSS` once per document: via `installScrollers`, or `watchSideways` on a page without them. */
export function installSidewaysScrollers(document: Document): void {
  if (document.getElementById("cmux-sideways-scrollers")) return;
  const style = document.createElement("style");
  style.id = "cmux-sideways-scrollers";
  style.textContent = SIDEWAYS_SCROLLER_CSS;
  (document.head ?? document.documentElement).appendChild(style);
}

/** Appended to every @pierre/trees `unsafeCSS`: the same rule for the tree's list. Its `:hover` selector overrides the library's hover reveal. */
export const PIERRE_TREES_SCROLLER_CSS = `
[data-file-tree-virtualized-scroll='true'],
[data-file-tree-virtualized-scroll='true']:hover {
  --trees-scrollbar-thumb-current: var(--cmux-scroller-rest, transparent);
}
[data-file-tree-virtualized-scroll='true'][${SCROLLING_ATTRIBUTE}] {
  --trees-scrollbar-thumb-current: var(--trees-scrollbar-thumb);
}
`;

/**
 * The one scrollbar style, for "Always" (WebKit draws overlay scrollers otherwise): a thin thumb
 * in the theme's text color (`--cmux-scroller-thumb`) on no track, hidden at rest, shown while
 * scrolling or dragged; hover shows nothing (Leo 2026-11-22); near a shown thumb it widens
 * (`NEAR_ATTRIBUTE`).
 */
export const SCROLLER_ROOT_CSS = `
:root {
  --cmux-scroller-size: 8px;
  --cmux-scroller-thumb: color-mix(in srgb, currentColor 38%, transparent);
  /* Near the pointer the thumb widens (a thinner transparent border) and darkens. */
  --cmux-scroller-near-border: 1px;
  --cmux-scroller-thumb-near: color-mix(in srgb, currentColor 55%, transparent);
}
html[data-scrollers="legacy"] ::-webkit-scrollbar {
  width: var(--cmux-scroller-size);
  height: var(--cmux-scroller-size);
  background: transparent;
}
html[data-scrollers="legacy"] ::-webkit-scrollbar-track,
html[data-scrollers="legacy"] ::-webkit-scrollbar-track-piece,
html[data-scrollers="legacy"] ::-webkit-scrollbar-corner {
  background: transparent;
  border: 0;
  box-shadow: none;
}
html[data-scrollers="legacy"] ::-webkit-scrollbar-thumb {
  border: 2px solid transparent;
  border-radius: var(--cmux-scroller-size);
  background: transparent padding-box;
}
html[data-scrollers="legacy"] [${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb,
html[data-scrollers="legacy"][${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb,
html[data-scrollers="legacy"][${SCROLLING_ATTRIBUTE}] > body::-webkit-scrollbar-thumb,
html[data-scrollers="legacy"] ::-webkit-scrollbar-thumb:active {
  background-color: var(--cmux-scroller-thumb);
}
html[data-scrollers="legacy"] [${NEAR_ATTRIBUTE}]::-webkit-scrollbar-thumb,
html[data-scrollers="legacy"][${NEAR_ATTRIBUTE}]::-webkit-scrollbar-thumb,
html[data-scrollers="legacy"][${NEAR_ATTRIBUTE}] > body::-webkit-scrollbar-thumb {
  border-width: var(--cmux-scroller-near-border);
  background-color: var(--cmux-scroller-thumb-near);
}
:root [${SHOWN_SCROLLER_ATTRIBUTE}] {
  --cmux-shown-scroller-ink: 38%;
  overflow-y: scroll;
}
:root [${SHOWN_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar {
  width: var(--cmux-scroller-size);
  height: var(--cmux-scroller-size);
  background: transparent;
}
:root [${SHOWN_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-track,
:root [${SHOWN_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-track-piece,
:root [${SHOWN_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-corner {
  background: transparent;
  border: 0;
  box-shadow: none;
}
:root [${SHOWN_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-thumb,
:root [${SHOWN_SCROLLER_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  min-height: 24px;
  border: solid transparent;
  /* 2 px at rest and while it scrolls, the near border near the pointer, and between the two while
     followShownScrollerFade steps --cmux-shown-scroller-near (0 to 1). */
  border-width: calc(
    2px - (2px - var(--cmux-shown-scroller-near-border, var(--cmux-scroller-near-border, 1px))) *
      var(--cmux-shown-scroller-near, 0)
  );
  border-radius: var(--cmux-scroller-size);
  background: color-mix(in srgb, currentColor var(--cmux-shown-scroller-ink), transparent) padding-box;
}
:root[${SCROLLER_FADE_ATTRIBUTE}] [${SHOWN_SCROLLER_ATTRIBUTE}] {
  --cmux-shown-scroller-ink: 0%;
}
:root[${SCROLLER_FADE_ATTRIBUTE}] [${SHOWN_SCROLLER_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}] {
  --cmux-shown-scroller-ink: 38%;
}
/* Near the pointer, once shown, it widens and darkens through the same properties, so the script
   fades it there and back instead of the frame the pointer comes or goes. */
:root [${SHOWN_SCROLLER_ATTRIBUTE}][${NEAR_ATTRIBUTE}],
:root[${SCROLLER_FADE_ATTRIBUTE}] [${SHOWN_SCROLLER_ATTRIBUTE}][${NEAR_ATTRIBUTE}] {
  --cmux-shown-scroller-ink: 55%;
  --cmux-shown-scroller-near: 1;
}
`;

/** Marks a scrollable card (hover cards, the update popover): the shared thin card scroller and edge fades. Put it on the scroll container and call `installScrollEdges`. */
export const CARD_SCROLL_ATTRIBUTE = "data-cmux-card-scroll";
/** On a card scroller while content lies above its top or below its bottom edge. */
export const MORE_ABOVE_ATTRIBUTE = "data-cmux-more-above";
export const MORE_BELOW_ATTRIBUTE = "data-cmux-more-below";

/** Which edges of a scroller have content past them (half pixel slack for zoom). */
export function scrollEdges(box: { scrollTop: number; clientHeight: number; scrollHeight: number }): {
  above: boolean;
  below: boolean;
} {
  return {
    above: box.scrollTop > 0.5,
    below: box.scrollTop + box.clientHeight < box.scrollHeight - 0.5,
  };
}

/** On a sideways scroller while content lies past its left or right edge. A mask fades that edge, so the fade suits any background (user 2026-11-07: "markdown
missing fade now"). */
export const MORE_LEFT_ATTRIBUTE = "data-more-left";
export const MORE_RIGHT_ATTRIBUTE = "data-more-right";

/** Which side edges of a scroller have content past them (half pixel slack for zoom). */
export function sidewaysEdges(box: { scrollLeft: number; clientWidth: number; scrollWidth: number }): {
  left: boolean;
  right: boolean;
} {
  return {
    left: box.scrollLeft > 0.5,
    right: box.scrollLeft + box.clientWidth < box.scrollWidth - 0.5,
  };
}

/** Sets `MORE_LEFT_ATTRIBUTE` and `MORE_RIGHT_ATTRIBUTE` on `box` from its scroll position. */
export function markSidewaysEdges(box: Element): void {
  const edges = sidewaysEdges(box);
  if (box.hasAttribute(MORE_LEFT_ATTRIBUTE) !== edges.left) box.toggleAttribute(MORE_LEFT_ATTRIBUTE, edges.left);
  if (box.hasAttribute(MORE_RIGHT_ATTRIBUTE) !== edges.right) box.toggleAttribute(MORE_RIGHT_ATTRIBUTE, edges.right);
}

/**
 * Keeps `MORE_ABOVE_ATTRIBUTE` and `MORE_BELOW_ATTRIBUTE` on `element` current: now, on scroll and
 * on size changes of it or its content. The fades have no transition, so Reduce Motion has
 * nothing to still. Returns the stop function.
 */
export function installScrollEdges(element: HTMLElement): () => void {
  let lastAbove = element.hasAttribute(MORE_ABOVE_ATTRIBUTE);
  let lastBelow = element.hasAttribute(MORE_BELOW_ATTRIBUTE);
  const prepareUpdate = (fromObserver: boolean): (() => void) | undefined => {
    // Preserve fade attributes across hidden-tab 0x0 collapse during ResizeObserver callbacks.
    if (fromObserver && element.clientHeight <= 0 && element.scrollHeight <= 0 && (lastAbove || lastBelow)) {
      return undefined;
    }
    const edges = scrollEdges(element);
    if (edges.above === lastAbove && edges.below === lastBelow) return undefined;
    return () => {
      if (edges.above !== lastAbove) {
        lastAbove = edges.above;
        element.toggleAttribute(MORE_ABOVE_ATTRIBUTE, edges.above);
      }
      if (edges.below !== lastBelow) {
        lastBelow = edges.below;
        element.toggleAttribute(MORE_BELOW_ATTRIBUTE, edges.below);
      }
    };
  };
  const update = () => {
    prepareUpdate(false)?.();
  };
  const onResize = (): (() => void) | undefined => prepareUpdate(true);
  update();
  element.addEventListener("scroll", update, { passive: true });
  const targets: Element[] = [element];
  for (const child of element.children) targets.push(child);
  const stopResize = observeElementsResize(targets, onResize);
  return () => {
    element.removeEventListener("scroll", update);
    stopResize();
  };
}

/**
 * The card scroller (2026-10-20): a 3 px thumb on no track, hidden at rest, shown while scrolling
 * or dragged (never hover), whatever the macOS setting (native twin: ThinScroller.swift). An edge
 * with content past it fades over `--cmux-card-fade`; the scroller's own column never fades.
 */
export const CARD_SCROLLER_CSS = `
[${CARD_SCROLL_ATTRIBUTE}] {
  --cmux-card-fade: 28px;
  --cmux-card-scroller: 7px;
  overflow-y: auto;
  overscroll-behavior: contain;
}
[${CARD_SCROLL_ATTRIBUTE}]::-webkit-scrollbar { width: var(--cmux-card-scroller); height: var(--cmux-card-scroller); background: transparent; }
[${CARD_SCROLL_ATTRIBUTE}]::-webkit-scrollbar-track,
[${CARD_SCROLL_ATTRIBUTE}]::-webkit-scrollbar-corner { background: transparent; }
[${CARD_SCROLL_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  border: 2px solid transparent;
  border-radius: var(--cmux-card-scroller);
  background: transparent padding-box;
}
[${CARD_SCROLL_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb,
[${CARD_SCROLL_ATTRIBUTE}]::-webkit-scrollbar-thumb:active {
  background-color: var(--cmux-scroller-thumb);
}
[${CARD_SCROLL_ATTRIBUTE}][${NEAR_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  border-width: 0.5px;
  background-color: var(--cmux-scroller-thumb-near);
}
/* Picker columns (data-cmux-scroll-only): no card's thumb shows on hover any more; these also keep
   the scroll ink near the pointer instead of the near ink, so only a scroll ever colours them. */
:root [${CARD_SCROLL_ATTRIBUTE}][data-cmux-scroll-only] {
  --cmux-card-scroll-only-thumb: transparent;
}
:root [${CARD_SCROLL_ATTRIBUTE}][data-cmux-scroll-only][${SCROLLING_ATTRIBUTE}] {
  --cmux-card-scroll-only-thumb: var(--cmux-scroller-thumb);
}
:root [${CARD_SCROLL_ATTRIBUTE}][data-cmux-scroll-only]::-webkit-scrollbar-thumb {
  background-color: var(--cmux-card-scroll-only-thumb);
}
[${CARD_SCROLL_ATTRIBUTE}][${MORE_BELOW_ATTRIBUTE}] {
  --cmux-card-mask: linear-gradient(to bottom, #000 calc(100% - var(--cmux-card-fade)), transparent);
}
[${CARD_SCROLL_ATTRIBUTE}][${MORE_ABOVE_ATTRIBUTE}] {
  --cmux-card-mask: linear-gradient(to bottom, transparent, #000 var(--cmux-card-fade));
}
[${CARD_SCROLL_ATTRIBUTE}][${MORE_ABOVE_ATTRIBUTE}][${MORE_BELOW_ATTRIBUTE}] {
  --cmux-card-mask: linear-gradient(to bottom, transparent, #000 var(--cmux-card-fade), #000 calc(100% - var(--cmux-card-fade)), transparent);
}
[${CARD_SCROLL_ATTRIBUTE}]:is([${MORE_ABOVE_ATTRIBUTE}], [${MORE_BELOW_ATTRIBUTE}]) {
  -webkit-mask: var(--cmux-card-mask) left top / calc(100% - var(--cmux-card-scroller)) 100% no-repeat,
    linear-gradient(#000, #000) right top / var(--cmux-card-scroller) 100% no-repeat;
  mask: var(--cmux-card-mask) left top / calc(100% - var(--cmux-card-scroller)) 100% no-repeat,
    linear-gradient(#000, #000) right top / var(--cmux-card-scroller) 100% no-repeat;
}
`;

/** On a shown scroller (`SHOWN_SCROLLER_ATTRIBUTE`) with a track inset at its ends and a thumb clear while its box settles (the agent composer). See `MINIMAL_SCROLLER_CSS`. */
export const MINIMAL_SCROLLER_ATTRIBUTE = "data-cmux-minimal-scroller";

/** On a minimal scroller whose box is moving to a height its content fits (composer/fieldGrowth.ts): mid-move content is taller than the box but nothing will scroll, so no thumb is drawn. See `MINIMAL_SCROLLER_CSS`. */
export const SETTLING_SCROLLER_ATTRIBUTE = "data-cmux-scroller-settling";

/**
 * The composer's additions to a shown scroller (the element carries both attributes; lane, ink,
 * scroll fade and near look come from `SHOWN_SCROLLER_ATTRIBUTE`, `followShownScrollerFade`). The
 * thumb shows only while scrolling or with the pointer near its lane, then fades, like Claude
 * desktop (Leo 2026-11-22: "the thumb only appears when it's relevant INSTEAD OF ALWAYS SHOWING UP
 * LIKE ..."); it formerly stayed drawn while the draft overflowed (Leo 2026-10-21, superseded).
 *
 * The track stops `--cmux-minimal-scroller-inset` short of each end, clear of rounded corners;
 * `--cmux-minimal-scroller-inset-end`, if set, replaces it at the bottom (above the button row,
 * composerLocation.css).
 *
 * While the box moves to a height the content fits (`SETTLING_SCROLLER_ATTRIBUTE`) the thumb
 * stays clear (Leo 2026-11-08: "when we have the composer grow a bit if it's not long enough to actually be
 * scrollable stop showing a flash of the thumb scrollbar"). Only the ink goes; lane, overflow and
 * text width stay, so nothing rewraps. Comes after `SCROLLER_ROOT_CSS` so it beats the scrolling ink at equal specificity.
 */
export const MINIMAL_SCROLLER_CSS = `
:root [${MINIMAL_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-track {
  margin-top: var(--cmux-minimal-scroller-inset, 0px);
  margin-bottom: var(--cmux-minimal-scroller-inset-end, var(--cmux-minimal-scroller-inset, 0px));
}
:root [${MINIMAL_SCROLLER_ATTRIBUTE}][${SETTLING_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-thumb,
:root [${MINIMAL_SCROLLER_ATTRIBUTE}][${SETTLING_SCROLLER_ATTRIBUTE}][${NEAR_ATTRIBUTE}]::-webkit-scrollbar-thumb,
:root [${MINIMAL_SCROLLER_ATTRIBUTE}][${SETTLING_SCROLLER_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  background: transparent;
}
`;

/** On a compact scrollable input (the annotation comment textarea) whose thumb must never flash on mount, focus, hover, resize or typing, and only appears while actively scrolling inside it. See `SCROLL_ONLY_THUMB_CSS`. */
export const SCROLL_ONLY_THUMB_ATTRIBUTE = "data-cmux-scroll-only-thumb";

/**
 * Scroll-only thumb styling across both macOS overlay and legacy scrollbar modes (Leo, 2026-12-15:
 * "remove the thumb from flashing in/appearing whatsoever bc it just appears for such a short stint
 * that it's meaningless!!! only when someone's SCROLLING inside it or something should it maybe
 * appear"). Defining `::-webkit-scrollbar` suppresses OS native overlay flashes during auto-grow or
 * caret scrolling while keeping the thumb transparent until `SCROLLING_ATTRIBUTE` (or thumb drag).
 */
export const SCROLL_ONLY_THUMB_CSS = `
:root [${SCROLL_ONLY_THUMB_ATTRIBUTE}] {
  --cmux-scroll-only-thumb: transparent;
}
:root [${SCROLL_ONLY_THUMB_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}] {
  --cmux-scroll-only-thumb: color-mix(in srgb, var(--cmux-text, var(--agent-text, currentColor)) 38%, transparent);
}
:root [${SCROLL_ONLY_THUMB_ATTRIBUTE}]::-webkit-scrollbar {
  width: var(--cmux-scroller-size, 8px);
  height: var(--cmux-scroller-size, 8px);
  background: transparent;
}
:root [${SCROLL_ONLY_THUMB_ATTRIBUTE}]::-webkit-scrollbar-track,
:root [${SCROLL_ONLY_THUMB_ATTRIBUTE}]::-webkit-scrollbar-corner {
  background: transparent;
}
:root [${SCROLL_ONLY_THUMB_ATTRIBUTE}]::-webkit-scrollbar-thumb {
  border: 2px solid transparent;
  border-radius: var(--cmux-scroller-size, 8px);
  background: var(--cmux-scroll-only-thumb) padding-box;
}
:root [${SCROLL_ONLY_THUMB_ATTRIBUTE}]::-webkit-scrollbar-thumb:active {
  background: color-mix(in srgb, var(--cmux-text, var(--agent-text, currentColor)) 55%, transparent) padding-box;
}
`;

/**
 * Opt-in marker for any tool-call scroll container whose scrollbar must never show a native macOS
 * overlay rollover track/gutter or border lines when hovering, clicking, or dragging the thumb.
 * See `TOOL_SCROLLER_CSS`.
 */
export const TOOL_SCROLLER_ATTRIBUTE = "data-cmux-tool-scroller";

/**
 * Tool-call scroll containers styled with a gutter-free thin thumb across both `overlay` and
 * `legacy` macOS scrollbar modes (Leo, 2026-12-18: "we should not have a scroll gutter when the
 * user clicks on the thumb in tool calls!").
 *
 * Under macOS "Automatically"/"When scrolling" (`data-scrollers="overlay"`), a scrollable box
 * without explicit `::-webkit-scrollbar` rules uses WebKit's native overlay `NSScroller`, which
 * expands into a translucent bordered track/gutter right over right-aligned durations (`50s`,
 * `22s`, `49s`) on thumb hover or click/drag. Styling these containers via `::-webkit-scrollbar`
 * draws only the thin themed pill thumb on a transparent, borderless track while keeping
 * `overflow-y: auto` so short runs reserve zero width and overflowing rows stay clear of the thumb.
 */
export const TOOL_SCROLLER_TARGETS = [
  `[${TOOL_SCROLLER_ATTRIBUTE}]`,
  ".cv-run-scroll",
  ".cv-tool-output__markdown",
  ".cv-mcp-call__body",
  ".cv-tool-detail__value",
  `.cv-tool-output:not([${SIDEWAYS_SCROLLER_ATTRIBUTE}])`,
  ".cv-filepeek__body",
  ".cv-edit-diff__body",
  ".cv-dispatch__text",
  ".cv-run-elsewhere__tree",
  ".cv-run-elsewhere__output",
  ".acpmux-shell-block-output",
] as const;

const toolScrollerRules = (suffix: string) =>
  TOOL_SCROLLER_TARGETS.map((selector) => `:root ${selector}${suffix}`).join(",\n");

export const TOOL_SCROLLER_CSS = `
${toolScrollerRules("::-webkit-scrollbar")} {
  width: var(--cmux-scroller-size, 8px);
  height: var(--cmux-scroller-size, 8px);
  background: transparent;
}
${toolScrollerRules("::-webkit-scrollbar-track")},
${toolScrollerRules("::-webkit-scrollbar-track-piece")},
${toolScrollerRules("::-webkit-scrollbar-corner")} {
  background: transparent;
  border: 0;
  box-shadow: none;
}
${toolScrollerRules("::-webkit-scrollbar-thumb")} {
  min-height: 24px;
  border: 2px solid transparent;
  border-radius: var(--cmux-scroller-size, 8px);
  background: transparent padding-box;
}
${toolScrollerRules(`[${SCROLLING_ATTRIBUTE}]::-webkit-scrollbar-thumb`)} {
  background-color: var(--cmux-scroller-thumb);
}
${toolScrollerRules(`[${NEAR_ATTRIBUTE}]::-webkit-scrollbar-thumb`)},
${toolScrollerRules("::-webkit-scrollbar-thumb:active")} {
  border-width: var(--cmux-scroller-near-border);
  background-color: var(--cmux-scroller-thumb-near);
}
`;

/** On a scroller whose track stops short of its ends: `--cmux-inset-scroller-start` below the top (clear of a sticky header) and `--cmux-inset-scroller-end` above the bottom (clear of a rounded corner; the edited-files card). Only a drawn scrollbar has a track ("Show scroll bars: Always", `data-scrollers="legacy"`); WebKit's overlay one keeps its own. */
export const INSET_SCROLLER_ATTRIBUTE = "data-cmux-inset-scroller";

export const INSET_SCROLLER_CSS = `
html[data-scrollers="legacy"] [${INSET_SCROLLER_ATTRIBUTE}]::-webkit-scrollbar-track {
  margin-top: var(--cmux-inset-scroller-start, 0px);
  margin-bottom: var(--cmux-inset-scroller-end, 0px);
}
`;

/** Installs once per document: root rules, card, minimal and inset scrollers, Monaco rule, resize handles' layer, wheel marks, pointer-near marks. */
export function installScrollers(document: Document, timers: ScrollTimers = defaultTimers): void {
  if (!document.getElementById("cmux-scrollers")) {
    const style = document.createElement("style");
    style.id = "cmux-scrollers";
    style.textContent =
      SCROLLER_ROOT_CSS +
      CARD_SCROLLER_CSS +
      MINIMAL_SCROLLER_CSS +
      SCROLL_ONLY_THUMB_CSS +
      TOOL_SCROLLER_CSS +
      INSET_SCROLLER_CSS +
      MONACO_SCROLLER_CSS +
      RESIZE_HANDLE_CSS;
    (document.head ?? document.documentElement).appendChild(style);
  }
  installSidewaysScrollers(document);
  installScrollingMarks(document, timers);
  installScrollerProximity(document);
  installMonacoThumbHold(document);
}
