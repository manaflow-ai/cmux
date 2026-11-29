// A box another part of the pane draws into or watches (the dock, the toasts' top host), held
// outside React state. As state, the box arriving with the chat's first draw set the pane's state
// from its ref and ran the whole pane again before the first paint (about 30 ms of a relaunch's
// open on the Linux bench). Held here, only the parts that read it draw again (`SlotElement`,
// `useSlotElement`), and a watcher (`watch`) runs as the box comes or goes.
import { createElement, Fragment, type ReactNode, useState, useSyncExternalStore } from "react";

export type ElementSlot<T extends Element> = {
  /** The ref callback for the box. */
  readonly ref: (element: T | null) => void;
  readonly current: () => T | null;
  readonly subscribe: (changed: () => void) => () => void;
  /** Runs `use` for the box now and for each new one; what it returns is undone when the box goes. */
  readonly watch: (use: (element: T | null) => (() => void) | void) => () => void;
};

export function elementSlot<T extends Element>(): ElementSlot<T> {
  let element: T | null = null;
  const listeners = new Set<() => void>();
  const subscribe = (changed: () => void) => {
    listeners.add(changed);
    return () => void listeners.delete(changed);
  };
  return {
    ref: (next) => {
      if (next === element) return;
      element = next;
      for (const changed of [...listeners]) changed();
    },
    current: () => element,
    subscribe,
    watch: (use) => {
      let undo = use(element) ?? undefined;
      let seen = element;
      const off = subscribe(() => {
        if (element === seen) return;
        seen = element;
        undo?.();
        undo = use(element) ?? undefined;
      });
      return () => {
        off();
        undo?.();
        undo = undefined;
      };
    },
  };
}

/** One slot for the component's life. */
export function useElementSlot<T extends Element>(): ElementSlot<T> {
  return useState(() => elementSlot<T>())[0];
}

const noBox = () => null;

/** The slot's box; the calling component alone draws again when it changes. */
export function useSlotElement<T extends Element>(slot: ElementSlot<T>): T | null {
  return useSyncExternalStore(slot.subscribe, slot.current, noBox);
}

/** Draws `children` with the slot's box, again (alone) when the box changes. */
export function SlotElement<T extends Element>({
  slot,
  children,
}: {
  slot: ElementSlot<T>;
  children: (element: T | null) => ReactNode;
}) {
  return createElement(Fragment, null, children(useSlotElement(slot)));
}
