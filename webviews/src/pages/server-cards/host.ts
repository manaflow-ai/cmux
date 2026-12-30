// The server page's host: the menu bar item's popover (ServerPanelPopover.swift), one route at a time
// (`#/server-panel`). The page measures its route and the popover takes that size in the same frame.
import { useLayoutEffect, useRef, type RefObject } from "react";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { PageClient } from "../shared/pageClient";

export const CardOps = {
  /** `{card, height, width}` (CSS px) → null: the route's measured size. */
  resize: "cmux.card.resize",
} as const;

const CARD_HASH_RE = /^#\/([a-z0-9-]+)/;

/** The route a hash names (`#/server-panel` → `server-panel`), or null. */
export function cardOfHash(hash: string): string | null {
  const match = CARD_HASH_RE.exec(hash);
  return match ? match[1]! : null;
}

/** Reports `ref`'s size to the popover whenever it changes (the first layout included). */
export function useCardSize(client: PageClient | null, card: string, ref: RefObject<HTMLElement | null>): void {
  const last = useRef<{ client: PageClient; card: string; width: number; height: number } | undefined>(undefined);
  const readSize = (): { client: PageClient; card: string; width: number; height: number } | undefined => {
    const element = ref.current;
    if (!client || !element) return undefined;
    const width = Math.ceil(element.offsetWidth);
    const height = Math.ceil(element.offsetHeight);
    if (
      height <= 0 ||
      (last.current?.client === client &&
        last.current.card === card &&
        last.current.width === width &&
        last.current.height === height)
    ) {
      return undefined;
    }
    return { client, card, width, height };
  };
  const sendSize = (next: { client: PageClient; card: string; width: number; height: number } | undefined) => {
    if (!next) return;
    if (
      last.current?.client === next.client &&
      last.current.card === next.card &&
      last.current.width === next.width &&
      last.current.height === next.height
    ) {
      return;
    }
    last.current = next;
    void next.client.call(CardOps.resize, { card: next.card, width: next.width, height: next.height }).catch(() => {
      if (last.current === next) last.current = undefined;
    });
  };
  const latestRead = useRef(readSize);
  const latestSend = useRef(sendSize);
  // A step change may resize the card before the observer runs.
  useLayoutEffect(() => {
    latestRead.current = readSize;
    latestSend.current = sendSize;
    latestSend.current(latestRead.current());
  });
  useLayoutEffect(() => {
    const element = ref.current;
    if (!element) return;
    const doc = element.ownerDocument;
    let pending = false;
    const stopResize = observeElementResize(element, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const next = latestRead.current();
      if (!next) return;
      return () => latestSend.current(next);
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        latestSend.current(latestRead.current());
      }
    }, doc);
    return () => {
      stopResize();
      stopVisibility();
    };
  }, [ref]);
}
