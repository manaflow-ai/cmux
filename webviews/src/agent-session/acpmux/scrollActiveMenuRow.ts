import { isPageHidden } from "../../ui/visibleInterval";

/** Keep the keyboard's active option visible inside the menu's own scroll container. */
export function scrollActiveMenuRow(menu: HTMLElement | null, id: string): void {
  if (!menu || isPageHidden(menu.ownerDocument)) return;
  const row = menu.ownerDocument.getElementById(id);
  if (row && menu.contains(row)) row.scrollIntoView?.({ block: "nearest" });
}
