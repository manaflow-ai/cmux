import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

const pendingByMenu = new WeakMap<HTMLElement, () => void>();

function scrollNow(menu: HTMLElement, id: string): void {
  const row = menu.ownerDocument.getElementById(id);
  if (row && menu.contains(row)) row.scrollIntoView?.({ block: "nearest" });
}

/** Keep the keyboard's active option visible inside the menu's own scroll container.
 *  Returns a cleanup function when a hidden-tab scroll is deferred until the page returns visible. */
export function scrollActiveMenuRow(menu: HTMLElement | null, id: string): (() => void) | undefined {
  if (!menu) return undefined;
  pendingByMenu.get(menu)?.();
  pendingByMenu.delete(menu);
  const doc = menu.ownerDocument;
  if (!isPageHidden(doc)) {
    scrollNow(menu, id);
    return undefined;
  }
  let done = false;
  let stop = () => {};
  const cancel = () => {
    if (done) return;
    done = true;
    if (pendingByMenu.get(menu) === cancel) pendingByMenu.delete(menu);
    stop();
  };
  const replay = () => {
    if (done || isPageHidden(doc)) return;
    cancel();
    if (!menu.isConnected) return;
    scrollNow(menu, id);
  };
  stop = onPageVisibilityChange((hidden) => {
    if (!hidden) replay();
  }, doc);
  pendingByMenu.set(menu, cancel);
  if (!isPageHidden(doc)) {
    replay();
    return undefined;
  }
  return cancel;
}
