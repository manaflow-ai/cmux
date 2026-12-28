// Whether Option is held, the Mac menus' way to show more (a menu's alternate items, Finder's
// "Show Inspector"). The harness updates footer shows its versions only while it is (HarnessUpdates.tsx).
import { useSyncExternalStore } from "react";

type OptionStore = {
  held: boolean;
  listeners: Set<() => void>;
  attached: boolean;
  key: (event: KeyboardEvent) => void;
  pointer: (event: MouseEvent) => void;
  release: () => void;
};

const stores = new WeakMap<Window, OptionStore>();

function getStore(view: Window): OptionStore {
  let store = stores.get(view);
  if (store) return store;
  const sync = (next: boolean) => {
    if (next === store!.held) return;
    store!.held = next;
    for (const listener of store!.listeners) listener();
  };
  store = {
    held: false,
    listeners: new Set(),
    attached: false,
    key: (event: KeyboardEvent) => sync(event.key === "Alt" ? event.type === "keydown" : event.altKey),
    pointer: (event: MouseEvent) => sync(event.altKey),
    release: () => sync(false),
  };
  stores.set(view, store);
  return store;
}

function subscribe(listener: () => void): () => void {
  const view = globalThis.window;
  if (!view) return () => undefined;
  const store = getStore(view);
  store.listeners.add(listener);
  if (!store.attached) {
    store.attached = true;
    view.addEventListener("keydown", store.key, true);
    view.addEventListener("keyup", store.key, true);
    view.addEventListener("pointermove", store.pointer, { capture: true, passive: true });
    view.addEventListener("blur", store.release);
  }
  return () => {
    store.listeners.delete(listener);
    if (store.listeners.size === 0 && store.attached) {
      store.attached = false;
      store.held = false;
      view.removeEventListener("keydown", store.key, true);
      view.removeEventListener("keyup", store.key, true);
      view.removeEventListener("pointermove", store.pointer, true);
      view.removeEventListener("blur", store.release);
    }
  };
}

function getSnapshot(): boolean {
  const view = globalThis.window;
  if (!view) return false;
  return stores.get(view)?.held ?? false;
}

/// True while Option is down. It reads a keydown or keyup of Option, and the `altKey` of a pointer
/// move (Option held before the menu opened, so no key event came), at capture on the window so a
/// menu that handles its own keys never hides them; leaving the window lets go of it.
export function useOptionHeld(): boolean {
  return useSyncExternalStore(subscribe, getSnapshot, () => false);
}
