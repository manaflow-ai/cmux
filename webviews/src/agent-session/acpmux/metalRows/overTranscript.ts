// Metal only (AgentPaneMetalSolo.swift): the app draws the transcript natively over this page above its bottom stack, and
// says so with `data-metal-transcript="solo"`. What the page draws over the transcript is under the app's view then, so the
// page tells the app where each such thing is, and the app leaves those places to the page.
import { useSyncExternalStore } from "react";
import { OVERLAY_SELECTOR, useNativeOverlayReport } from "../session-info/native/overlays";
import { JUMP_LATEST_SHOWN } from "../transcriptSelectors";

/// The popups Session Info steps behind, and what covers the transcript alone: the find bar, a subagent view's corner,
/// the picture and diagram viewer, a file dragged over the pane, Jump to latest or its pill while it shows (AppJump.tsx),
/// the Reply chip, a prompt open for typing (`visibility: hidden` while it does not show, for each is found as
/// it mounts).
export const OVER_TRANSCRIPT = `${OVERLAY_SELECTOR}, .acpmux-find__bar, .acpmux-view-corner, .acpmux-image-viewer, .acpmux-drop-overlay, .cv-selection-reply, .metal-edit, ${JUMP_LATEST_SHOWN}`;

export const metalOnly = () => globalThis.document?.documentElement.dataset.metalTranscript === "solo";

function subscribe(listener: () => void): () => void {
  const observer = new MutationObserver(listener);
  observer.observe(document.documentElement, { attributes: true, attributeFilter: ["data-metal-transcript"] });
  return () => observer.disconnect();
}

export const useMetalOnly = (): boolean => useSyncExternalStore(subscribe, metalOnly, () => false);

export function useOverTranscriptReport(): void {
  useNativeOverlayReport(useMetalOnly(), OVER_TRANSCRIPT);
}
