import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

const pendingByMenu = new WeakMap<HTMLElement, () => void>();

function scrollNow(menu: HTMLElement, id: string): void {
  const row = menu.ownerDocument.getElementById(id);
  if (row && menu.contains(row)) row.scrollIntoView?.({ block: "nearest" });
}

/** Keep the keyboard's active option visible inside the menu's own scroll container. */
export function scrollActiveMenuRow(menu: HTMLElement | null, id: string): void {
  if (!menu) return;
  pendingByMenu.get(menu)?.();
  pendingByMenu.delete(menu);
  const doc = menu.ownerDocument;
  if (!isPageHidden(doc)) {
    scrollNow(menu, id);
    return;
  }
  let active = true;
  let stop = () => {};
  const cancel = () => {
    if (!active) return;
    active = false;
    if (pendingByMenu.get(menu) === cancel) pendingByMenu.delete(menu);
    stop();
  };
  const replay = () => {
    if (!active || isPageHidden(doc)) return;
    cancel();
    if (!menu.isConnected) return;
    scrollNow(menu, id);
  };
  stop = onPageVisibilityChange((hidden) => {
    if (!hidden) replay();
  }, doc);
  pendingByMenu.set(menu, cancel);
  if (!isPageHidden(doc)) replay();
}
