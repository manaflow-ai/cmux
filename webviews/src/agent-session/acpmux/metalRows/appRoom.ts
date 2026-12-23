// Where the app's transcript is on the page, for what the page lays over it: the box of its own transcript, which is under it.
import { transcriptClip } from "../conversation/selectionReplyModel";

export const scroller = () => document.querySelector(".acpmux-scroll");

export type Room = { left: number; top: number; from: number; to: number };

/** Where `shell` is in the window, and from where to where the transcript shows. */
export function roomIn(shell: Element): Room {
  const { left, top } = shell.getBoundingClientRect();
  const { top: from, bottom: to } = transcriptClip(document, scroller());
  return { left, top, from, to };
}

/** Runs `changed` when that room may be another. */
export function watchRoom(changed: () => void, ...more: (Element | null)[]): () => void {
  if (typeof ResizeObserver !== "function") return () => {};
  const sizes = new ResizeObserver(changed);
  for (const node of [scroller(), document.querySelector(".acpmux-dock"), ...more]) if (node) sizes.observe(node);
  return () => sizes.disconnect();
}
