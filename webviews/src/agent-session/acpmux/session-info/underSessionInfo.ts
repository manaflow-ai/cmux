// A card that sits directly under the open Session Info (the computer use live preview,
// computerUse/computerUsePreview.css), as the Codex app stacks its preview under its summary panel.
// Session Info publishes on the pane's shell where that card goes, and the card publishes the room
// it takes, which Session Info's height leaves free (sessionInfo.css). Each side measures once per
// resize of its own box (one ResizeObserver), never in a per-frame loop.
import { useLayoutEffect } from "react";
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// The layout's gap between two cards: the card under Session Info sits this far below it.
export const SESSION_INFO_STACK_GAP = 8;

/// The card's place under the panel, in px of the chat stage's own box (the card's containing block):
/// its top the panel's foot plus the gap, less the stage's top in the shell (`stageTop`); its right
/// edge the panel's. Floating, the panel keeps `margin` from the stage's right edge, so the card does
/// too. Pushing, the panel is beside the stage, so the card reaches past the stage's edge by the
/// panel's width; pushing by less than its full room (`room`, SessionInfo.tsx pushedRoom), by the room
/// less the panel's margin.
export function underSessionInfo(
  panel: { top: number; height: number; width: number },
  stageTop: number,
  push: boolean,
  margin: number,
  room?: number,
): { top: number; right: number } {
  return {
    top: Math.round(panel.top + panel.height + SESSION_INFO_STACK_GAP - stageTop),
    right: push ? (room === undefined ? -Math.round(panel.width) : margin - Math.round(room)) : margin,
  };
}

/// The room a card under the panel takes from the panel's height: its own height and the gap.
export const underSessionInfoRoom = (cardHeight: number) => Math.round(cardHeight) + SESSION_INFO_STACK_GAP;

const PANEL = ":scope > aside.acpmux-session-info";
const STAGE = ":scope > .acpmux-main > .acpmux-stage";
const TOP = "--acpmux-session-info-under-top";
const RIGHT = "--acpmux-session-info-under-right";
const ROOM = "--acpmux-session-info-under-room";

/// The top of `node` in `shell`'s box, by its offset parents (a translate never moves it).
function topIn(node: HTMLElement, shell: HTMLElement): number {
  let top = 0;
  for (let at: Element | null = node; at && at !== shell; at = (at as HTMLElement).offsetParent) {
    top += (at as HTMLElement).offsetTop;
  }
  return top;
}

/// While the panel is drawn, publishes on `shell` where a card under it goes
/// (--acpmux-session-info-under-top and -right): again when the panel resizes, and when its place
/// (`push`, `under`: its top) changes.
export function useUnderSessionInfo(
  shell: HTMLElement | null | undefined,
  drawn: boolean,
  push: boolean,
  margin: number,
  under?: string,
  room?: number,
): void {
  useLayoutEffect(() => {
    const panel = drawn ? shell?.querySelector<HTMLElement>(PANEL) : null;
    if (!shell || !panel) return;
    let stage = shell.querySelector<HTMLElement>(STAGE);
    let lastTop = "";
    let lastRight = "";
    const doc = shell.ownerDocument;
    let pending = false;
    // Phase 1 reads layout cleanly; Phase 2 writes shell CSS vars before paint so sibling
    // ResizeObserver listeners (e.g. useUnderSessionInfoRoom) never hit forced style recalcs.
    const prepareWrite = (): (() => void) | undefined => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      // Ignore hidden-tab 0x0 collapse once published so panel offsets don't reset across tab switches.
      if (panel.offsetHeight <= 0 && panel.offsetWidth <= 0 && lastTop !== "") return;
      if (!stage || !stage.isConnected) stage = shell.querySelector<HTMLElement>(STAGE);
      const place = underSessionInfo(
        { top: panel.offsetTop, height: panel.offsetHeight, width: panel.offsetWidth },
        stage ? topIn(stage, shell) : 0,
        push,
        margin,
        room,
      );
      const nextTop = `${place.top}px`;
      const nextRight = `${place.right}px`;
      if (nextTop === lastTop && nextRight === lastRight) return;
      return () => {
        if (nextTop !== lastTop) {
          lastTop = nextTop;
          shell.style.setProperty(TOP, nextTop);
        }
        if (nextRight !== lastRight) {
          lastRight = nextRight;
          shell.style.setProperty(RIGHT, nextRight);
        }
      };
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        prepareWrite()?.();
      }
    }, doc);
    prepareWrite()?.();
    const sync = prepareWrite;
    const stopResize = observeElementResize(panel, sync);
    return () => {
      stopVisibility();
      stopResize();
      shell.style.removeProperty(TOP);
      shell.style.removeProperty(RIGHT);
    };
  }, [shell, drawn, push, margin, under, room]);
}

/// While `card` shows, publishes on its pane's shell the room it takes under the panel
/// (--acpmux-session-info-under-room), again when it resizes (a frame of another shape, the done state).
export function useUnderSessionInfoRoom(card: HTMLElement | null): void {
  useLayoutEffect(() => {
    const shell = card?.closest<HTMLElement>(".acpmux-shell");
    if (!card || !shell) return;
    const doc = shell.ownerDocument;
    let lastRoom = "";
    let pending = false;
    const prepareWrite = (): (() => void) | undefined => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      // Ignore hidden-tab 0x0 collapse once published so card room doesn't reset to 0px across tab switches.
      if (card.offsetHeight <= 0 && card.offsetWidth <= 0 && lastRoom !== "") return;
      const nextRoom = `${underSessionInfoRoom(card.offsetHeight)}px`;
      if (nextRoom === lastRoom) return;
      return () => {
        if (nextRoom !== lastRoom) {
          lastRoom = nextRoom;
          shell.style.setProperty(ROOM, nextRoom);
        }
      };
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        prepareWrite()?.();
      }
    }, doc);
    prepareWrite()?.();
    const sync = prepareWrite;
    const stopResize = observeElementResize(card, sync);
    return () => {
      stopVisibility();
      stopResize();
      shell.style.removeProperty(ROOM);
    };
  }, [card]);
}
