// Metal only (AgentPaneMetalSolo.swift): the app draws the transcript natively over this page above its bottom stack, and
// says so with `data-metal-transcript="solo"`. What the page draws over the transcript is under the app's view then, so the
// page tells the app where each such thing is, and the app leaves those places to the page.
import { useSyncExternalStore } from "react";
import {
  OVERLAY_SELECTOR,
  overlayRect,
  useNativeOverlayReport,
  type OverlayRect,
  type StillOverlays,
} from "../session-info/native/overlays";
import { JUMP_LATEST_SHOWN } from "../transcriptSelectors";

/// The popups Session Info steps behind, and what covers the transcript alone: the find bar, a subagent view's corner,
/// the picture and diagram viewer, a file dragged over the pane, Jump to latest or its pill while it shows (AppJump.tsx),
/// the Reply chip, a prompt and a comment open for typing (`visibility: hidden` while they do not show, for they are found as
/// they mount), the prompt rail's card.
export const OVER_TRANSCRIPT = `${OVERLAY_SELECTOR}, .acpmux-find__bar, .acpmux-view-corner, .acpmux-image-viewer, .acpmux-drop-overlay, .cv-selection-reply, .metal-edit, .cv-annotation-editor, .acpmux-minimap__card, ${JUMP_LATEST_SHOWN}`;

const RAIL = "acpmux-minimap__rail";

/// The prompt rail and the strip beside it, as far as the text: what is over the transcript's words is the app's there, but for
/// the ticks that reach into them under the pointer.
function railRects(elements: Iterable<Element>, zoom: number): { rects: OverlayRect[]; moving: boolean } {
  const rects: OverlayRect[] = [];
  let moving = false;
  const all = [...elements] as HTMLElement[];
  const rail = all.find((element) => element.classList.contains(RAIL));
  const scroller = rail?.closest(".acpmux-scroll")?.getBoundingClientRect();
  if (!rail || !scroller) return { rects, moving };
  const gutter = Number(rail.dataset.gutter ?? Number.POSITIVE_INFINITY);
  const right = rail.dataset.side === "right";
  const text = right ? scroller.right - gutter : scroller.left + gutter;
  const beside = (box: OverlayRect): OverlayRect =>
    right ? { ...box, left: Math.max(box.left, text) } : { ...box, right: Math.min(box.right, text) };
  const over = (box: OverlayRect) => (right ? box.left < text : box.right > text);
  const add = (box: OverlayRect) => {
    if (box.right > box.left) rects.push(box);
  };
  for (const element of all) {
    const box = overlayRect(element, zoom);
    if (box) add(beside(box));
    if (element !== rail || !box || !over(box) || rail.dataset.hovering === undefined) continue;
    moving = true;
    for (const tick of rail.querySelectorAll(".acpmux-minimap__bar, .acpmux-minimap__dot")) {
      const drawn = overlayRect(tick, zoom);
      if (drawn && over(drawn)) add(right ? { ...drawn, right: text } : { ...drawn, left: Math.max(drawn.left, text) });
    }
  }
  return { rects, moving };
}

const STILL_OVER_TRANSCRIPT: StillOverlays = {
  selector: `.${RAIL}, .acpmux-minimap__strip`,
  rects: railRects,
};

export const metalOnly = () => globalThis.document?.documentElement.dataset.metalTranscript === "solo";

function subscribe(listener: () => void): () => void {
  if (typeof MutationObserver !== "function") return () => undefined;
  const observer = new MutationObserver(listener);
  observer.observe(document.documentElement, { attributes: true, attributeFilter: ["data-metal-transcript"] });
  return () => observer.disconnect();
}

export const useMetalOnly = (): boolean => useSyncExternalStore(subscribe, metalOnly, () => false);

export function useOverTranscriptReport(): void {
  useNativeOverlayReport(useMetalOnly(), OVER_TRANSCRIPT, STILL_OVER_TRANSCRIPT);
}
