// A composer menu's rows past MENU_WINDOW_AT draw only near the menu's viewport (Leo, 2026-11-18:
// "we draw the visible area, right?"). The + menu takes the host's catalog rows and the mode menu
// takes the agent's modes, and neither bounds them. The rows stay in flow between spacers, so the
// menu keeps its width and row CSS, and each mounted row is measured once it draws. A menu at or
// under the bound draws every row as before.
//
// Base UI's menu moves focus across its mounted items only, so a windowed menu takes the keys that
// would stop at the window's edge: the arrows (wrapping), Home, End and typeahead, over every row.
// The focused row stays mounted when the menu scrolls away from it, and the menu opens at its
// current row; a keyboard open focuses that row.
import { useLayoutEffect, useState, type KeyboardEvent } from "react";
import { focusRoute } from "./focusRoute";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

/** Menus with more rows than this draw only the rows near their viewport. */
export const MENU_WINDOW_AT = 50;
/** Base UI's typeahead reset (TYPEAHEAD_RESET_MS). */
const TYPEAHEAD_RESET_MS = 500;
export const SCROLLER = ".ui-popup-scroll";
/** The shortest menu row, for how many rows a viewport can hold. */
export const MIN_ROW_HEIGHT = 20;
/** A windowed menu row's place in the menu. Only a windowed menu draws it (popupHost keeps such a menu in the page). */
export const ROW_ATTRIBUTE = "data-menu-row";

function sumSizes(sizes: readonly number[]): number {
  let total = 0;
  for (let i = 0; i < sizes.length; i += 1) total += sizes[i]!;
  return total;
}

/** One open windowed menu: where the keyboard is, across its sections. Mutated by events, never read in render. */
export class MenuWindow {
  /** Each section's first row in the menu's order. */
  private starts: number[] = [0];
  total = 0;
  private label: (row: number) => string = () => "";
  /** The menu row that last had focus: it stays mounted. */
  focused = -1;
  /** A row the keyboard moved to before it mounted: it takes focus once drawn. */
  pending: number | undefined;
  /** The row a keyboard open lands on (the current one). */
  private opensAt: number | undefined;
  private settled = false;
  private typed = "";
  private typedFrom = -1;
  private typedTimer: ReturnType<typeof setTimeout> | undefined;
  private scrollers = new Map<number, (index: number) => void>();

  /** The menu's sections (their row counts), row labels for typeahead and the row it opens at. */
  update(sizes: readonly number[], label: (row: number) => string, opensAt: number | undefined) {
    this.starts = sectionStarts(sizes);
    this.total = sumSizes(sizes);
    this.label = label;
    this.opensAt = opensAt;
  }

  private start(section: number): number {
    return this.starts[section] ?? 0;
  }

  private sectionOf(row: number): number {
    let section = 0;
    while (section + 1 < this.starts.length && this.starts[section + 1]! <= row) section++;
    return section;
  }

  /** A section's rows, mounted: it scrolls to its own row `index`. */
  register(section: number, scrollTo: (index: number) => void): () => void {
    this.scrollers.set(section, scrollTo);
    return () => {
      if (this.scrollers.get(section) === scrollTo) this.scrollers.delete(section);
    };
  }

  /** A row took focus. */
  rowFocused(row: number) {
    this.settled = true;
    this.focused = row;
  }

  /**
   * A keyboard open: Base UI highlights its first mounted item and focuses it a frame later, by
   * which time the menu has scrolled to its current row and that item is gone, so focus stayed on
   * the menu button. The row the menu opened at takes it (row 0 when it has no current row).
   */
  settleOpen(scope: HTMLElement) {
    if (this.settled) return;
    const active = scope.ownerDocument.activeElement;
    if (!scope.querySelector("[data-highlighted]") || (active && scope.contains(active))) return;
    this.settled = true;
    this.moveTo(this.opensAt ?? 0, scope);
  }

  /**
   * Focus menu row `row`: at once when it is drawn, else once its section has scrolled to it. The row
   * with focus stays drawn until then (a removed focused row would hand focus to Base UI's recovery).
   */
  moveTo(row: number, scope: HTMLElement) {
    const element = scope.querySelector<HTMLElement>(`[${ROW_ATTRIBUTE}="${row}"]`);
    if (element) {
      this.pending = undefined;
      focusRow(element);
      return;
    }
    this.pending = row;
    const section = this.sectionOf(row);
    this.scrollers.get(section)?.(row - this.start(section));
  }

  /** The keys Base UI would take over the mounted items only. True when it took the key. */
  keyDown(event: KeyboardEvent<HTMLElement>): boolean {
    if (
      event.defaultPrevented ||
      event.nativeEvent?.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      this.total === 0
    )
      return false;
    const scope = event.currentTarget;
    const on = (event.target as Element).closest?.(`[${ROW_ATTRIBUTE}]`);
    // A key before the last one's row has drawn moves on from that row.
    const from = this.pending ?? (on && scope.contains(on) ? Number(on.getAttribute(ROW_ATTRIBUTE)) : -1);
    let target: number | undefined;
    switch (event.key) {
      case "ArrowDown":
        if (event.shiftKey) {
          (event as { preventBaseUIHandler?: () => void }).preventBaseUIHandler?.();
          return false;
        }
        target = from < 0 ? 0 : (from + 1) % this.total;
        break;
      case "ArrowUp":
        if (event.shiftKey) {
          (event as { preventBaseUIHandler?: () => void }).preventBaseUIHandler?.();
          return false;
        }
        target = from < 0 ? this.total - 1 : (from - 1 + this.total) % this.total;
        break;
      case "Home":
        if (event.shiftKey) {
          (event as { preventBaseUIHandler?: () => void }).preventBaseUIHandler?.();
          return false;
        }
        target = 0;
        break;
      case "End":
        if (event.shiftKey) {
          (event as { preventBaseUIHandler?: () => void }).preventBaseUIHandler?.();
          return false;
        }
        target = this.total - 1;
        break;
      default:
        target = this.typeahead(event.key, from);
    }
    if (target === undefined) return false;
    event.preventDefault();
    (event as { preventBaseUIHandler?: () => void }).preventBaseUIHandler?.();
    if (target !== from) this.moveTo(target, scope);
    return true;
  }

  /** Base UI's typeahead (useTypeahead), over every row: the next row whose label starts with what was typed. */
  private typeahead(key: string, from: number): number | undefined {
    if (key.length !== 1 || (key === " " && this.typed === "")) return undefined;
    clearTimeout(this.typedTimer);
    this.typedTimer = setTimeout(() => {
      this.typed = "";
    }, TYPEAHEAD_RESET_MS);
    // The same letter again cycles through the rows it starts.
    const fresh = this.typed === "";
    this.typed = this.typed === key ? key : this.typed + key;
    if (fresh) this.typedFrom = from;
    const query = this.typed.toLowerCase();
    const start = this.typed.length === 1 ? from + 1 : Math.max(this.typedFrom, 0);
    // Stops at the first match; a key with no match walks the rows once, as Base UI's does.
    for (let offset = 0; offset < this.total; offset++) {
      const row = (start + offset) % this.total;
      if (this.label(row).toLowerCase().startsWith(query)) {
        if (this.typed.length === 1) this.typedFrom = row;
        return row;
      }
    }
    if (key !== " ") this.typed = "";
    return key === " " ? from : undefined;
  }

  private swallowSpaceUp = false;

  /**
   * Space while a typeahead string is pending continues it (Base UI's items ignore it then, through
   * Base UI's own typeahead, which a windowed menu replaces), so the row under focus does not act.
   * A document capture listener, ahead of the row's own key handlers.
   */
  spaceKey(event: globalThis.KeyboardEvent) {
    if (event.key !== " ") return;
    if (event.type === "keyup") {
      if (!this.swallowSpaceUp) return;
      this.swallowSpaceUp = false;
    } else {
      if (
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey
      )
        return;
      const scope = (event.target as Element | null)?.closest?.<HTMLElement>(".ui-popup");
      const on = (event.target as Element).closest?.(`[${ROW_ATTRIBUTE}]`);
      if (this.typed === "" || !scope || !on || !scope.contains(on)) return;
      const from = Number(on.getAttribute(ROW_ATTRIBUTE));
      const target = this.typeahead(" ", from);
      if (target !== undefined && target !== from) this.moveTo(target, scope);
      this.swallowSpaceUp = true;
    }
    event.preventDefault();
    event.stopPropagation();
  }

  /**
   * Base UI keeps the highlighted item as an index among the mounted items, which moves when rows
   * mount or unmount above it: the focused row tells it its place again, so the highlight stays on it.
   */
  resync(scope: HTMLElement) {
    const active = scope.ownerDocument.activeElement as HTMLElement | null;
    const row = active?.parentElement;
    if (!active || !row?.hasAttribute(ROW_ATTRIBUTE) || !scope.contains(row) || active.hasAttribute("data-highlighted"))
      return;
    active.dispatchEvent(new FocusEvent("focusin", { bubbles: true }));
  }

  /** Clears pending typeahead timer/state when the page hides. */
  clearTypeahead() {
    clearTimeout(this.typedTimer);
    this.typedTimer = undefined;
    this.typed = "";
    this.swallowSpaceUp = false;
  }

  /** The menu closed: the next open starts afresh. */
  reset() {
    this.clearTypeahead();
    this.focused = -1;
    this.pending = undefined;
    this.settled = false;
  }
}

/** The person's key (an arrow, Home, End, typeahead or a keyboard open) moves to this row. */
export function focusRow(element: HTMLElement) {
  const item = element.firstElementChild as HTMLElement | null;
  focusRoute(item, "person", "a key moved through a long menu: the row it names", { preventScroll: true });
  element.scrollIntoView({ block: "nearest" });
}

/**
 * The menu's window state, or `undefined` for a menu at or under MENU_WINDOW_AT rows (it draws them
 * all). Whether a menu windows does not follow `open`, so a closing menu does not draw every row in
 * its fade; each open starts afresh.
 */
export function useMenuWindow(
  open: boolean,
  sizes: readonly number[],
  label: (row: number) => string,
  opensAt: number | undefined,
): MenuWindow | undefined {
  const [menu] = useState(() => new MenuWindow());
  const total = sumSizes(sizes);
  useLayoutEffect(() => {
    menu.update(sizes, label, opensAt);
  });
  useLayoutEffect(() => {
    if (!open) return;
    const doc = typeof document === "undefined" ? undefined : document;
    if (!doc) return;
    const space = (event: globalThis.KeyboardEvent) => menu.spaceKey(event);
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      doc.addEventListener("keydown", space, true);
      doc.addEventListener("keyup", space, true);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      doc.removeEventListener("keydown", space, true);
      doc.removeEventListener("keyup", space, true);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detach();
        menu.clearTypeahead();
      } else {
        attach();
      }
    }, doc);
    if (!isPageHidden(doc)) attach();
    return () => {
      stopVisibility();
      detach();
      menu.reset();
    };
  }, [open, menu]);
  return total > MENU_WINDOW_AT ? menu : undefined;
}

/** Each section's first row in the menu's order. */
export function sectionStarts(sizes: readonly number[]): number[] {
  const starts: number[] = [];
  let next = 0;
  for (const size of sizes) {
    starts.push(next);
    next += size;
  }
  return starts;
}
