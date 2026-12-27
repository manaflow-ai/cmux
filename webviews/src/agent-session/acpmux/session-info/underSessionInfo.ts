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
    let raf = 0;
    let pending = false;
    const publish = () => {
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
      if (nextTop !== lastTop) {
        lastTop = nextTop;
        shell.style.setProperty(TOP, nextTop);
      }
      if (nextRight !== lastRight) {
        lastRight = nextRight;
        shell.style.setProperty(RIGHT, nextRight);
      }
    };
    const schedule = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (raf) return;
      if (typeof requestAnimationFrame !== "function") {
        publish();
        return;
      }
      raf = requestAnimationFrame(() => {
        raf = 0;
        publish();
      });
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (raf && typeof cancelAnimationFrame === "function") {
          cancelAnimationFrame(raf);
          raf = 0;
          pending = true;
        }
      } else if (pending) {
        pending = false;
        schedule();
      }
    }, doc);
    publish();
    const stopResize = observeElementResize(panel, schedule);
    return () => {
      stopVisibility();
      if (raf && typeof cancelAnimationFrame === "function") cancelAnimationFrame(raf);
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
    let raf = 0;
    let pending = false;
    const publish = () => {
      const nextRoom = `${underSessionInfoRoom(card.offsetHeight)}px`;
      if (nextRoom !== lastRoom) {
        lastRoom = nextRoom;
        shell.style.setProperty(ROOM, nextRoom);
      }
    };
    const schedule = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (raf) return;
      if (typeof requestAnimationFrame !== "function") {
        publish();
        return;
      }
      raf = requestAnimationFrame(() => {
        raf = 0;
        publish();
      });
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (raf && typeof cancelAnimationFrame === "function") {
          cancelAnimationFrame(raf);
          raf = 0;
          pending = true;
        }
      } else if (pending) {
        pending = false;
        schedule();
      }
    }, doc);
    publish();
    const stopResize = observeElementResize(card, schedule);
    return () => {
      stopVisibility();
      if (raf && typeof cancelAnimationFrame === "function") cancelAnimationFrame(raf);
      stopResize();
      shell.style.removeProperty(ROOM);
    };
  }, [card]);
}
