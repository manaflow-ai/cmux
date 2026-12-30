// The rows beside the bottom stack stay in sight (besideStack.ts): the stack's surfaces' gutters and
// the room outside their top corners, written straight to the scroller's mask variables, no render.
// Read again when the stack, the scroller or a surface changes size, when a surface's own motion
// ends (the tray settling in on its entrance translate), and when the dock's children or a surface's
// `data-card` change (a ghost tray removed; the tray's corners rounding as it turns into a card).
// The stack can also move with no size changing: Session Info pushing the chat over shifts it inside
// a scroller of the same size. So an attribute change on any of the stack's ancestors, and the end of
// an ancestor's own motion, read it again on the next frame (one read per frame at most).
import { useLayoutEffect, type RefObject } from "react";
import { createSharedResizeObserver } from "../../../ui/sharedResizeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "../../../ui/spinnerClock";
import { isPageHidden } from "../../../ui/visibleInterval";
import { experimentArm } from "../../../experiments/experiment";
import { experimentSwitchOn, subscribeExperimentSwitches } from "../../../experiments/switches";
import { dockBand } from "../dockBand.experiment";
import { DOCK_NOTICE } from "../noticeSlotModel";
// The asks stack has no surface of its own: a "Needs your input" line and a card. The rows stay in
// sight across its band but for what it draws (besideStack.ts `bandMask`).
import { bandMask, besideMask, clippedRect, joinMasks, type BandHole } from "./besideStack";

const VARIABLES = ["--acpmux-beside-images", "--acpmux-beside-sizes", "--acpmux-beside-positions"] as const;
// Ancestor attributes that never move or resize the dock (scrollbar thumb state, accessibility
// metadata): skip scheduling a rAF mask repaint when only these mutate on `<html>` or ancestors.
const NON_LAYOUT_ANCESTOR_ATTRS = new Set([
  "data-cmux-scrolling",
  "data-cmux-scroller-near",
  "data-cmux-scroller-fade",
  "aria-busy",
  "aria-live",
  "aria-label",
  "aria-describedby",
  "title",
]);
const SURFACE = ".acpmux-running-tray, .acpmux-composer-box, .acpmux-asks-stack > *";
const ASKS = ":scope > .acpmux-asks-stack";
/// Settings > Advanced > Experiments > See-Through Dock (`experiments.seeThroughDock`, off by default):
/// the asks stack and the dock notices hide only what they draw. Off keeps today's mask, which ends
/// the rows at the stack's top.
export const SEE_THROUGH_DOCK = "seeThroughDock";
/// What a pending ask draws (PendingAsks.tsx): its label, its Dismiss and its card. Any other part of
/// the asks stack (a permission card, the folder trust bar) is drawn whole.
const PENDING_PARTS =
  ".acpmux-pending-ask__label, .acpmux-pending-ask__dismiss, .acpmux-pending-ask > .acpmux-next-step";

/// What `root` draws, as boxes in `box`'s coordinates: each element that paints (a fill, a border, a
/// shadow, glass), each replaced element (an icon, a field), and each line of its words. A notice
/// line with no fill of its own (the switch notice, the managed banner, the host's line) hides the
/// rows behind its words and buttons only, never across its whole width (Leo, 2026-11-17: "why do
/// you have the entire row blanked out? don't ever do that").
const drawn = (root: HTMLElement, box: DOMRect): BandHole[] => {
  const holes: BandHole[] = [];
  const push = (rect: DOMRect, radius: number) => {
    if (rect.width <= 0.25 || rect.height <= 0.25) return;
    holes.push({
      left: rect.left - box.left,
      top: rect.top - box.top,
      right: rect.right - box.left,
      bottom: rect.bottom - box.top,
      radius,
    });
  };
  for (const element of [root, ...root.querySelectorAll<HTMLElement>("*")]) {
    const style = getComputedStyle(element);
    if (style.visibility === "hidden" || style.display === "none") continue;
    const background = style.backgroundColor.trim();
    const transparentBackground =
      !background || background === "transparent" || background.endsWith(", 0)") || background.endsWith("/ 0)");
    const paints =
      !transparentBackground ||
      style.backgroundImage !== "none" ||
      style.boxShadow !== "none" ||
      (style.borderStyle !== "none" && style.borderWidth !== "0px") ||
      (!!style.backdropFilter && style.backdropFilter !== "none") ||
      (style.getPropertyValue("-webkit-backdrop-filter") || "none") !== "none" ||
      element.matches("svg, img, input, textarea, select, canvas, video");
    if (paints) push(element.getBoundingClientRect(), Number.parseFloat(style.borderTopLeftRadius) || 0);
  }
  const words = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const range = document.createRange();
  for (let node = words.nextNode(); node; node = words.nextNode()) {
    if (!node.textContent?.trim()) continue;
    range.selectNodeContents(node);
    for (const line of range.getClientRects()) push(line, 0);
  }
  range.detach();
  return holes;
};

/// Keeps `scroller`'s beside-the-stack mask layers on `dock`'s surfaces. `ghostClass` marks the copy
/// of a tray that left, which takes no room.
export function useBesideStack(
  dock: HTMLElement | null | undefined,
  scroller: RefObject<HTMLElement | null>,
  ghostClass: string,
) {
  useLayoutEffect(() => {
    const view = scroller.current;
    if (!dock || !view) return;
    // Read once per stack: an arm changes with a reload (the gallery's arm, the debug key).
    const arm = experimentArm(dockBand);
    const querySurfaces = () =>
      Array.from(dock.querySelectorAll<HTMLElement>(`:scope > .acpmux-running-tray, .acpmux-composer-box`));
    let cachedSurfaces: HTMLElement[] = [];
    let cachedAsks: HTMLElement | null = null;
    let observedAsks: HTMLElement | null = null;
    let partsReady = false;
    const getAsks = (): HTMLElement | null => {
      if (partsReady && (!cachedAsks || (cachedAsks.isConnected && cachedAsks.parentElement === dock))) {
        return cachedAsks;
      }
      cachedAsks = dock.querySelector<HTMLElement>(ASKS);
      return cachedAsks;
    };
    const doc = dock.ownerDocument;
    let lastSeeThrough: boolean | undefined;
    let lastMaskRequired: boolean | undefined;
    let sawVisibleBox = false;
    let dirtyWhileHidden = false;
    let frame = 0;
    const writtenVars: (string | undefined)[] = [undefined, undefined, undefined];
    type PaintPlan = {
      seeThrough: boolean;
      maskRequired: boolean;
      values: [string | undefined, string | undefined, string | undefined];
    };
    const planPaint = (fromObserver = false): PaintPlan | undefined => {
      if (frame) {
        cancelAnimationFrame(frame);
        frame = 0;
      }
      if (isPageHidden(doc)) {
        dirtyWhileHidden = true;
        return undefined;
      }
      const box = view.getBoundingClientRect();
      // Ignore hidden-tab 0x0 collapse once a visible scroller box was measured so mask vars do not clear.
      if (fromObserver && box.width <= 0 && box.height <= 0 && sawVisibleBox) {
        dirtyWhileHidden = true;
        return undefined;
      }
      if (box.width > 0 && box.height > 0) sawVisibleBox = true;
      dirtyWhileHidden = false;
      const stack = dock.getBoundingClientRect();
      // A stack in the flow under the view (or with no box) reaches over no row.
      const over = stack.height > 0 && stack.top < box.bottom;
      let cardStyle: CSSStyleDeclaration | undefined;
      const placed: Parameters<typeof besideMask>[0][number][] = [];
      if (over) {
        let needsQuery = !partsReady;
        if (!needsQuery) {
          let hasComposer = false;
          for (let i = 0; i < cachedSurfaces.length; i += 1) {
            const s = cachedSurfaces[i]!;
            if (!s.isConnected) {
              needsQuery = true;
              break;
            }
            if (s.classList.contains("acpmux-composer-box")) hasComposer = true;
          }
          if (!hasComposer) needsQuery = true;
        }
        const list = needsQuery ? (cachedSurfaces = querySurfaces()) : cachedSurfaces;
        for (let i = 0; i < list.length; i += 1) {
          const surface = list[i]!;
          if (!surface.isConnected || surface.classList.contains(ghostClass)) continue;
          const rect = surface.getBoundingClientRect();
          const style = getComputedStyle(surface);
          const isCard = surface.classList.contains("acpmux-composer-box");
          if (isCard && !cardStyle) cardStyle = style;
          placed.push({
            left: rect.left - box.left,
            top: rect.top - box.top,
            right: rect.right - box.left,
            bottom: Math.min(rect.bottom, box.bottom) - box.top,
            radiusLeft: Number.parseFloat(style.borderTopLeftRadius) || 0,
            radiusRight: Number.parseFloat(style.borderTopRightRadius) || 0,
            card: isCard,
          });
        }
      }
      const seeThrough = experimentSwitchOn(SEE_THROUGH_DOCK);
      const asks = over && seeThrough ? getAsks() : null;
      let band: ReturnType<typeof bandMask>;
      if (asks) {
        const area = asks.getBoundingClientRect();
        const holes: BandHole[] = [];
        for (const part of asks.children) {
          if (!part.classList.contains("acpmux-pending-ask")) {
            holes.push(...drawn(part as HTMLElement, box));
            continue;
          }
          // A leaving ask keeps its card laid out while `useFold` shrinks the section and clips it.
          // The card's own rect still reports its full height during that motion, so using it as a
          // hole would hide the transcript below the visible part of the card and blank the rest of
          // the row. Clip every pending part to the section that actually paints it.
          const visible = part.getBoundingClientRect();
          for (const element of part.querySelectorAll<HTMLElement>(PENDING_PARTS)) {
            const rect = clippedRect(element.getBoundingClientRect(), visible);
            if (!rect) continue;
            holes.push({
              left: rect.left - box.left,
              top: rect.top - box.top,
              right: rect.right - box.left,
              bottom: rect.bottom - box.top,
              radius: Number.parseFloat(getComputedStyle(element).borderTopLeftRadius) || 0,
            });
          }
        }
        band = bandMask(
          { top: area.top - box.top, bottom: Math.min(area.bottom, box.bottom) - box.top, holes },
          box.width,
        );
      }
      const notices = over && seeThrough ? dock.querySelectorAll<HTMLElement>(DOCK_NOTICE) : null;
      let noticeMask: ReturnType<typeof bandMask>;
      if (notices) {
        for (let i = 0; i < notices.length; i += 1) {
          const notice = notices[i]!;
          const area = notice.getBoundingClientRect();
          const holes = drawn(notice, box);
          noticeMask = joinMasks(
            noticeMask,
            bandMask(
              { top: area.top - box.top, bottom: Math.min(area.bottom, box.bottom) - box.top, holes },
              box.width,
            ),
          );
        }
      }
      // The rows run under the card only where its glass frosts them (a see-through window, Lens,
      // Spectrum). An opaque window's card blurs nothing (composerStates.css `--glass-backdrop: none`)
      // and Reduce Transparency draws it solid: under them the rows read sharp through the prompt, so
      // the band stays as it ships (test/agent-pane-dock-band.test.ts).
      const frosts = (() => {
        if (arm === "shipped" || placed.length === 0) return false;
        const style =
          cardStyle ??
          (() => {
            const card = dock.querySelector<HTMLElement>(".acpmux-composer-box");
            return card ? getComputedStyle(card) : undefined;
          })();
        if (!style) return false;
        const blur = style.backdropFilter || style.getPropertyValue("-webkit-backdrop-filter");
        return !!blur && blur !== "none";
      })();
      const mask = joinMasks(
        joinMasks(besideMask(placed, box.width, frosts ? { arm, height: box.height } : undefined), band),
        noticeMask,
      );
      return {
        seeThrough,
        maskRequired: seeThrough || frosts,
        values: [mask?.images, mask?.sizes, mask?.positions],
      };
    };
    const applyPaint = (plan: PaintPlan) => {
      if (!view.isConnected || !dock.isConnected) return;
      // Apply DOM attribute & CSS variable writes after all layout reads (zero write-then-read thrash).
      // bottomStack.css passes the pointer through the asks stack's room only while its rows show.
      if (plan.seeThrough !== lastSeeThrough) {
        lastSeeThrough = plan.seeThrough;
        dock.toggleAttribute("data-see-through", plan.seeThrough);
      }
      if (plan.maskRequired !== lastMaskRequired) {
        lastMaskRequired = plan.maskRequired;
        view.toggleAttribute("data-mask-required", plan.maskRequired);
        dock.toggleAttribute("data-mask-required", plan.maskRequired);
      }
      for (let at = 0; at < VARIABLES.length; at += 1) {
        const value = plan.values[at];
        if (value === writtenVars[at]) continue;
        writtenVars[at] = value;
        const name = VARIABLES[at]!;
        if (value) view.style.setProperty(name, value);
        else view.style.removeProperty(name);
      }
    };
    const paint = () => {
      const plan = planPaint(false);
      if (plan) applyPaint(plan);
    };
    const nextFrame = () => {
      if (isPageHidden(doc)) {
        dirtyWhileHidden = true;
        return;
      }
      if (frame) return;
      frame = requestAnimationFrame(() => {
        frame = 0;
        paint();
      });
    };
    const sizes = createSharedResizeObserver(() => {
      const plan = planPaint(true);
      if (!plan) return;
      return () => applyPaint(plan);
    });
    const observedParts = new Set<Element>();
    // A new surface (a tray that opens) is sized from its first frame; a ghost tray removed frees
    // the room it held. Paint synchronously when visible so the floating mask stays lock-step with
    // dock DOM changes (zero 1-frame mask lag), while still short-circuiting when hidden.
    const children = new MutationObserver(() => {
      observeParts();
      paint();
    });
    // The asks stack's parts come and go inside it (an ask answered or dismissed), so its subtree's
    // children are watched as well, and each of its parts is sized.
    const observeParts = () => {
      cachedSurfaces = querySurfaces();
      const next = new Set<Element>(cachedSurfaces);
      const asks = dock.querySelector<HTMLElement>(ASKS);
      cachedAsks = asks;
      partsReady = true;
      if (asks) {
        next.add(asks);
        for (const part of asks.children) next.add(part);
        if (asks !== observedAsks) {
          observedAsks = asks;
          children.observe(asks, { childList: true });
        }
      } else {
        observedAsks = null;
      }
      for (const prev of observedParts) {
        if (!next.has(prev)) {
          sizes.unobserve(prev);
          observedParts.delete(prev);
        }
      }
      for (const part of next) {
        if (!observedParts.has(part)) {
          sizes.observe(part);
          observedParts.add(part);
        }
      }
    };
    // Consolidated attribute observer: dock `data-card` changes paint synchronously when visible
    // (keeping the mask lock-step with the card), while ancestor attribute shifts skip non-layout
    // scrollbar/aria attrs and coalesce onto the next animation frame.
    const attrObserver = new MutationObserver((records) => {
      let shouldRepaint = false;
      for (let i = 0; i < records.length; i += 1) {
        const record = records[i]!;
        const target = record.target;
        if (target === dock || dock.contains(target)) {
          paint();
          return;
        }
        const attr = record.attributeName;
        if (attr === PAGE_HIDDEN_ATTRIBUTE) {
          if (!isPageHidden(doc) && dirtyWhileHidden) {
            shouldRepaint = true;
            break;
          }
          continue;
        }
        if (attr && NON_LAYOUT_ANCESTOR_ATTRS.has(attr)) continue;
        shouldRepaint = true;
        break;
      }
      if (shouldRepaint) nextFrame();
    });
    const onVisibilityChange = () => {
      if (!isPageHidden(doc) && dirtyWhileHidden) nextFrame();
    };
    doc.addEventListener("visibilitychange", onVisibilityChange);
    sizes.observe(dock);
    sizes.observe(view);
    observeParts();
    children.observe(dock, { childList: true });
    attrObserver.observe(dock, { attributes: true, attributeFilter: ["data-card"], subtree: true });
    // Only a surface's own motion moves it; the composer's hovers and the tray's count rolls do not.
    const settled = (event: Event) => {
      if (event.target instanceof Element && event.target.matches(SURFACE)) paint();
    };
    dock.addEventListener("animationend", settled);
    dock.addEventListener("transitionend", settled);
    // The asks stack scrolls inside its own height in a short pane: its parts move with no size changing.
    // Ignore composer textarea and popup scrolls inside the dock.
    const onDockScroll = (event: Event) => {
      const asks = getAsks();
      if (asks && event.target instanceof Node && asks.contains(event.target)) nextFrame();
    };
    dock.addEventListener("scroll", onDockScroll, { capture: true, passive: true });
    // The person flips See-Through Dock in Settings: the mask follows at once.
    const unsubscribeSwitches = subscribeExperimentSwitches(nextFrame);
    // The stack's ancestors (the scroller writes its own mask variables, so it is never one here).
    for (let node = dock.parentElement; node; node = node.parentElement)
      if (node !== view) attrObserver.observe(node, { attributes: true });
    const ancestorSettled = (event: Event) => {
      if (event.target instanceof Node && event.target !== dock && event.target.contains(dock)) nextFrame();
    };
    document.addEventListener("animationend", ancestorSettled);
    document.addEventListener("transitionend", ancestorSettled);
    paint();
    return () => {
      sizes.disconnect();
      observedParts.clear();
      children.disconnect();
      attrObserver.disconnect();
      if (frame) cancelAnimationFrame(frame);
      dock.removeEventListener("animationend", settled);
      dock.removeEventListener("transitionend", settled);
      dock.removeEventListener("scroll", onDockScroll, true);
      unsubscribeSwitches();
      dock.removeAttribute("data-see-through");
      dock.removeAttribute("data-mask-required");
      view.removeAttribute("data-mask-required");
      doc.removeEventListener("visibilitychange", onVisibilityChange);
      document.removeEventListener("animationend", ancestorSettled);
      document.removeEventListener("transitionend", ancestorSettled);
      for (const name of VARIABLES) view.style.removeProperty(name);
    };
  }, [dock, scroller, ghostClass]);
}
