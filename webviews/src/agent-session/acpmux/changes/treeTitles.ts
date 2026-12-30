import { prefersReducedMotion } from "../../../ui/mediaQuery";
import { observeElementResize } from "../../../ui/sharedResizeObserver";
// Long names in the changes tree and the diff tab's files tree: clipped at the right edge with a fade (no ellipsis, no middle
// truncation that keeps the extension), the +N -M counts always whole, and on hover or keyboard
// focus the name scrolls once to show its end (the tabs' and workspaces' marquee: ui/titleFade.ts).
// Pierre renders the rows; TREE_TITLE_CSS lays its name out as one unclipped line inside the content
// section, and this layer measures which names are clipped (one read pass, then one write pass,
// after each change of rows) and runs the marquee on the hovered or focused one.
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { MOTION_SPRINGS, springCurve } from "../../../files-panel-motion";
import { marqueeKeyframes, marqueeTiming, titleFade, titleFadeMask } from "../../../ui/titleFade";
import { tunableValue } from "../../../experiments/tunable";
import { cssBezier } from "../../../ui/cubicBezier";
import { treeMarqueeEasing, treeNameFadeCurve } from "./treeMotion.experiment";
import { isAgentMotionOff } from "../../shared/motion";

const ROWS = '[data-type="item"]';
const CONTENT = '[data-item-section="content"]';
/** Padding before the first glyph that the marquee fades glyphs across (TREE_TITLE_CSS `--cmux-title-lead`). */
export const TITLE_LEAD_PX = 4;
/** Gap between a name and its +N -M counts that the fade reaches into (TREE_TITLE_CSS `--cmux-title-tail`). */
export const TITLE_TAIL_PX = 6;
/**
 * The rows' CSS for `attachTreeTitles`, in a tree's `unsafeCSS`: the changes view's tree
 * (diffTheme.ts) and the diff tab's files tree (pierre-options.ts). It turns off Pierre's middle
 * truncation, whose marker paints a solid block over the hidden letters (a dark box over glass).
 */
export const TREE_TITLE_CSS = /* css */ `
/* Long names: one unclipped line inside the content section, which clips
   it with a fade at its end (no ellipsis, no middle truncation keeping the extension); the counts
   never shrink. --cmux-title-lead is padding left of the first glyph, inside the section, that a
   marquee fades glyphs across; the negative margin keeps the name where Pierre puts it.
   --cmux-title-tail is the gap before the counts, also inside the section, so the fade ends at
   the counts (or the row's end) and the name uses all the room there is. */
[data-type="item"] [data-item-section="content"] {
  flex: 0 1 auto;
  min-width: 0;
  overflow: hidden;
  text-overflow: clip;
  white-space: nowrap;
  margin-inline-start: calc(-1 * var(--cmux-title-lead, 0px));
  padding-inline-start: var(--cmux-title-lead, 0px);
  padding-inline-end: var(--cmux-title-tail, 0px);
}
[data-type="item"] [data-item-section="content"] > * { width: max-content; min-width: max-content; max-width: none; }
[data-type="item"] [data-item-section="content"] [data-truncate-group-container] > div { flex: none; min-width: max-content; }
[data-type="item"] [data-item-section="content"] [data-truncate-container] { overflow: visible; min-width: max-content; }
[data-type="item"] [data-item-section="content"] [data-truncate-grid] { display: block; }
[data-type="item"] [data-item-section="content"] :is([data-truncate-content="overflow"], [data-truncate-marker-cell], [data-truncate-fill]) { display: none; }
[data-type="item"] [data-item-section="content"] [data-truncate-content="visible"] { white-space: pre; }
[data-type="item"] [data-item-section="content"][data-cmux-clipped] {
  -webkit-mask-image: var(--cmux-title-mask);
  mask-image: var(--cmux-title-mask);
}
[data-type="item"] [data-item-section="decoration"] { flex: 0 0 auto; margin-inline-start: auto; }
`;
/** The marquee is ambient: it never holds a gallery step (gallery/frame/experimentRunner.ts). */
const MARQUEE_ID = "cmux-ambient:marquee";
const NOOP = () => {};
const AGENT_MOTION_ATTRS = ["data-agent-motion"] as const;
const SHADOW_MUTATION_OPTIONS: MutationObserverInit = {
  subtree: true,
  childList: true,
  characterData: true,
  attributes: true,
  attributeFilter: ["data-item-path"],
};

const reducedMotion = () => prefersReducedMotion();

function rowOfEvent(event: Event): HTMLElement | null {
  const path = event.composedPath();
  for (let i = 0; i < path.length; i += 1) {
    const node = path[i];
    if (node instanceof HTMLElement && node.matches(ROWS)) return node;
  }
  return null;
}

/** Fades and scrolls the clipped names of the tree inside `container`. Returns the cleanup. */
export function attachTreeTitles(container: HTMLElement, options: { fadeWidth: number }): () => void {
  const host = container.querySelector<HTMLElement>("*");
  const shadow = host?.shadowRoot;
  if (!host || !shadow) return NOOP;
  host.style.setProperty("--cmux-title-fade", `${options.fadeWidth}px`);
  host.style.setProperty("--cmux-title-lead", `${TITLE_LEAD_PX}px`);
  host.style.setProperty("--cmux-title-tail", `${TITLE_TAIL_PX}px`);
  // The fade's curve and the scroll's easing are tunables (treeMotion.experiment.ts).
  host.style.setProperty(
    "--cmux-title-mask",
    titleFadeMask(tunableValue(treeNameFadeCurve), "var(--cmux-title-lead, 0px)", "var(--cmux-title-fade, 20px)"),
  );
  const marqueeEasing = cssBezier(tunableValue(treeMarqueeEasing));
  let frame = 0;
  let active: { row: HTMLElement; path: string; text: HTMLElement; animation: Animation } | null = null;
  let hovered: HTMLElement | null = null;
  let focused: HTMLElement | null = null;

  const readRows = () => {
    const reduce = reducedMotion();
    const rowNodes = shadow.querySelectorAll<HTMLElement>(ROWS);
    const rows: { row: HTMLElement; content: HTMLElement; fade: ReturnType<typeof titleFade> }[] = [];
    for (let i = 0; i < rowNodes.length; i += 1) {
      const row = rowNodes[i]!;
      const content = row.querySelector<HTMLElement>(CONTENT);
      const text = content?.firstElementChild as HTMLElement | null | undefined;
      if (!content || !text) continue;
      const span = content.clientWidth - TITLE_LEAD_PX;
      const fade = titleFade({
        // The name's box, or what overflows the section (a flattened folder's segments).
        // The section's box runs to the counts: the name stays clear of the gap before them at
        // rest, and a clipped name's fade spans that gap too.
        textWidth: Math.max(text.getBoundingClientRect().width, content.scrollWidth - TITLE_LEAD_PX - TITLE_TAIL_PX),
        span,
        visibleWidth: span - TITLE_TAIL_PX,
        trailingPadding: TITLE_TAIL_PX,
        fadeWidth: options.fadeWidth,
      });
      rows.push({ row, content, fade });
    }
    return { reduce, rows };
  };
  const writeRows = ({
    reduce,
    rows,
  }: {
    reduce: boolean;
    rows: { row: HTMLElement; content: HTMLElement; fade: ReturnType<typeof titleFade> }[];
  }) => {
    // Writes (guarded so unchanged rows do not dirty DOM attributes or trigger style recalcs).
    for (let i = 0; i < rows.length; i += 1) {
      const { row, content, fade } = rows[i]!;
      if (fade.truncated) {
        if (!("cmuxClipped" in content.dataset)) content.dataset.cmuxClipped = "";
        const travel = String(fade.marqueeTravel);
        if (content.dataset.cmuxTravel !== travel) content.dataset.cmuxTravel = travel;
      } else {
        if ("cmuxClipped" in content.dataset) delete content.dataset.cmuxClipped;
        if ("cmuxTravel" in content.dataset) delete content.dataset.cmuxTravel;
      }
      // Reduce Motion: no marquee, so the whole name is in the tooltip.
      if (reduce && fade.truncated) {
        const label = row.getAttribute("aria-label") ?? "";
        if (row.title !== label) row.title = label;
      } else if (row.hasAttribute("title")) {
        const label = row.getAttribute("aria-label") ?? "";
        if (row.title === label) row.removeAttribute("title");
      }
    }
  };
  const measure = () => {
    frame = 0;
    writeRows(readRows());
  };
  const doc = host.ownerDocument;
  let pending = false;
  const schedule = () => {
    if (isPageHidden(doc)) {
      pending = true;
      return;
    }
    if (!frame) frame = requestAnimationFrame(measure);
  };

  const stop = (animated: boolean) => {
    if (!active) return;
    const { text, animation } = active;
    active = null;
    if (!animated || isAgentMotionOff() || reducedMotion()) {
      animation.cancel();
      return;
    }
    // Where the name is on screen now: a name caught mid-scroll springs back from there.
    const shown = Number.parseFloat(getComputedStyle(text).translate) || 0;
    animation.cancel();
    if (Math.abs(shown) <= 0.5) return;
    const { durationMs, progress } = springCurve(MOTION_SPRINGS.disappear);
    const keyframes: Keyframe[] = [];
    const last = progress.length - 1;
    for (let i = 0; i < progress.length; i += 1) {
      keyframes.push({
        offset: i / last,
        translate: `${Math.round(shown * (1 - progress[i]!) * 100) / 100}px 0`,
      });
    }
    text.animate(keyframes, { duration: durationMs, easing: "linear", id: MARQUEE_ID });
  };

  // A host motion-policy change does not necessarily mutate the tree. Cancel the active marquee
  // directly so `ui.animationSpeed: off` cannot leave a Web Animation running until the next hover
  // or focus event. `stop(false)` also skips the spring-back animation under the off policy.
  const stopMotion = observeRootAttributes(container.ownerDocument, AGENT_MOTION_ATTRS, () => {
    if (isAgentMotionOff()) stop(false);
  });

  const start = (row: HTMLElement) => {
    if (isAgentMotionOff()) return;
    const path = row.dataset.itemPath ?? "";
    if (active?.row === row && active.path === path) return;
    stop(true);
    const content = row.querySelector<HTMLElement>(CONTENT);
    const text = content?.firstElementChild as HTMLElement | null | undefined;
    if (!content || !text || content.dataset.cmuxClipped === undefined) return;
    const travel = Number(content.dataset.cmuxTravel);
    const timing = marqueeTiming(travel, reducedMotion());
    if (!timing) return;
    const { keyframes, duration } = marqueeKeyframes(travel, timing, marqueeEasing);
    active = {
      row,
      path,
      text,
      animation: text.animate(keyframes, { duration, delay: timing.delayMs, id: MARQUEE_ID }),
    };
  };

  const target = () => hovered ?? focused;
  const update = () => {
    const row = target();
    if (row) start(row);
    else stop(true);
  };
  const onOver = (event: Event) => {
    hovered = rowOfEvent(event);
    update();
  };
  const onLeave = () => {
    hovered = null;
    update();
  };
  const onFocusIn = (event: Event) => {
    focused = rowOfEvent(event);
    update();
  };
  const onFocusOut = () => {
    focused = null;
    update();
  };

  // A reused row shows another name: measure again. A row reused under the active marquee stops it.
  const mutations = new MutationObserver(() => {
    if (active && (!active.row.isConnected || active.row.dataset.itemPath !== active.path)) stop(false);
    schedule();
  });
  mutations.observe(shadow, SHADOW_MUTATION_OPTIONS);
  let lastHostWidth = host.clientWidth;
  const onResize = (): (() => void) | undefined => {
    if (isPageHidden(doc)) {
      pending = true;
      return;
    }
    const width = host.clientWidth;
    if (width === lastHostWidth) {
      schedule();
      return;
    }
    lastHostWidth = width;
    if (frame) {
      cancelAnimationFrame(frame);
      frame = 0;
    }
    const measured = readRows();
    return () => {
      writeRows(measured);
    };
  };
  const stopResize = observeElementResize(host, onResize);
  shadow.addEventListener("pointerover", onOver);
  host.addEventListener("pointerleave", onLeave);
  shadow.addEventListener("focusin", onFocusIn);
  shadow.addEventListener("focusout", onFocusOut);
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      if (frame) {
        cancelAnimationFrame(frame);
        frame = 0;
        pending = true;
      }
    } else if (pending) {
      pending = false;
      schedule();
    }
  }, doc);
  schedule();
  return () => {
    stopVisibility();
    mutations.disconnect();
    stopResize();
    stopMotion();
    shadow.removeEventListener("pointerover", onOver);
    host.removeEventListener("pointerleave", onLeave);
    shadow.removeEventListener("focusin", onFocusIn);
    shadow.removeEventListener("focusout", onFocusOut);
    if (frame) cancelAnimationFrame(frame);
    stop(false);
  };
}
