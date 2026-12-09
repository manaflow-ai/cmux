// The transcript's soft edges (conversation.css `.acpmux-scroll[data-fade-top]`, `[data-fade-bottom]` and their
// `--acpmux-fade-*-reach`): written to the scroller by VirtualTranscript from its scroll handler and after each commit.

import { fadesBelow } from "../conversation/scrollAnchor";
import { transcriptFadeReach } from "../threadMinimap/model";
import { FOLLOW_BOTTOM_DEADBAND_PX } from "../virtualTranscriptModel";

/// Soft edges (conversation.css): the top once scrolled from the start, the bottom while more lies below,
/// each as deep as `transcriptFadeReach` says. Written to the scroller from the scroll handler and after each
/// commit, not rendered: a reach that moves each pixel near either end of the chat made every scroll frame
/// there a whole-transcript commit. Writes only what changed. `top` and `below` are px from either end.
export function paintSoftEdges(node: HTMLElement, top: number, below: number, following: boolean) {
  const fadeTop = top > 0.5;
  const fadeBottom = fadesBelow(following, below);
  if ((node.dataset.fadeTop === "true") !== fadeTop) {
    if (fadeTop) node.dataset.fadeTop = "true";
    else delete node.dataset.fadeTop;
  }
  if ((node.dataset.fadeBottom === "true") !== fadeBottom) {
    if (fadeBottom) node.dataset.fadeBottom = "true";
    else delete node.dataset.fadeBottom;
  }
  const topReach = String(transcriptFadeReach(top));
  const bottomReach = String(following ? 0 : transcriptFadeReach(below - FOLLOW_BOTTOM_DEADBAND_PX));
  if (node.style.getPropertyValue("--acpmux-fade-top-reach") !== topReach)
    node.style.setProperty("--acpmux-fade-top-reach", topReach);
  if (node.style.getPropertyValue("--acpmux-fade-bottom-reach") !== bottomReach)
    node.style.setProperty("--acpmux-fade-bottom-reach", bottomReach);
}
