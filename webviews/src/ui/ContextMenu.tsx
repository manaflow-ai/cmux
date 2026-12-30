import {
  cloneElement,
  isValidElement,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type MouseEvent as ReactMouseEvent,
  type ReactElement,
  type ReactNode,
  type RefObject,
  useId,
  useMemo,
} from "react";
import { createPortal } from "react-dom";
import { cx } from "./cx";
import { Spinner } from "../agent-session/acpmux/conversation/Spinner";
import { MenuCheckGlyph } from "./MenuCheckGlyph";
import { useScrollEdges } from "./scrollEdges";
import { hasNativeMenuPick, nativeMenu, pickedId, type NativeMenuRow } from "./nativeMenu";
import { useEscapingPopup, type AnchorBox } from "./popupHost";
import { pointerAnchor, usePointerMenuPosition } from "./pointerMenuPosition";
import { usePopupHost } from "./UiProvider";
import { useNativePopup, type NativePopupDescription } from "./nativePopup";
import type { NativePopupEvent } from "./popupProtocol";
import { popupAction } from "./popupDescriptors";
import { markPopupWithin, popupOpener } from "./popupWithin";
import { trackHeldMenuRelease } from "./pressRelease";
import { usePopupSettle } from "./popupSettle";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";
import { useExperimentArm } from "../experiments/useExperimentArm";
import { menuStyleV2 } from "./menuStyleV2.experiment";
import { menuRowStates } from "./menuRowStates.experiment";
import { arrangeMenuRows, isThenable, type ArrangedRow } from "./menuArrange";
import { opensUp, popupSide } from "./contextMenuSide";

/** An action in the standalone context menu. */
export interface ContextMenuItem {
  id: string;
  label: ReactNode;
  /** An icon before the label, as macOS shows on items such as Hide (HideableChrome.tsx). */
  icon?: ReactNode;
  /** The icon in the app's native menu: an SF Symbol or an icon pack name (nativeMenu.ts). */
  symbol?: string;
  ariaLabel?: string;
  disabled?: boolean;
  /** A toggle action; false still renders as a checkbox menu item. */
  checked?: boolean;
  /** Red; under menu-style-v2 the destructive rows move into one last group (menuArrange.ts). */
  destructive?: boolean;
  separatorBefore?: boolean;
  /** The row's key equivalent, in the trailing column (`⌘D`). */
  shortcut?: ReactNode;
  /** Why a disabled row is disabled, one line under its label ("Needs sign-in"); drawn under the
   *  menu-row-states experiment.
   * @status experimental */
  reason?: string;
  /**
   * Its `onSelect` returns a promise: under the menu-row-states experiment the menu stays open, the
   * row spins in its trailing slot until the promise settles, then the menu closes. Elsewhere it
   * closes at once, as any row.
   * @status experimental
   */
  async?: boolean;
  /** The rows of a submenu the row opens (to the inline end, flush with the row). The page draws a
   *  menu with a submenu; `onSelect` of the row itself does not run. */
  submenu?: readonly ContextMenuItem[];
  /** An `async` row returns its work's promise (the type stays `void`, so any handler fits). */
  onSelect(): void;
}

/** Details of the right-click (or Shift-F10) event that opened a context menu. */
export interface ContextMenuOpening {
  target: EventTarget | null;
  clientX: number;
  clientY: number;
  buttons: number;
}

export interface ContextMenuProps {
  items: readonly ContextMenuItem[];
  children: ReactNode;
  className?: string;
  popupClassName?: string;
  /**
   * "menu": a right-click over selected text opens this menu too (the surface offers its own
   * selected-text items, such as Cut and Copy). By default a selection keeps the host's menu.
   */
  selection?: "menu";
  /** Called as the menu opens, before it renders, so items can read what was under the pointer. */
  onOpen?(opening?: ContextMenuOpening): void;
  /** Targets (a CSS selector) that keep the host's own menu, such as a text field's Cut, Copy and Paste. */
  ignore?: string;
  /**
   * "own": only a right-click on this host's own DOM opens the menu. React passes events up from a
   * popup a child opened (a picker's search field), though the popup draws elsewhere on the page.
   */
  targets?: "own";
  /**
   * The one child element is the host itself: it takes the right-click and Shift-F10 handlers and
   * no wrapper is drawn, so the child keeps its place among its siblings (a flex slot's `>` and `+`
   * rules, such as Send before the composer's mic). `className` is unused then.
   */
  asChild?: boolean;
  /** Declarative rows for WebPopupHost; rows are never mounted or scraped when supplied. */
  native?: {
    model: NativePopupDescription;
    onEvent?(event: NativePopupEvent, item?: ContextMenuItem): void;
    onDismiss?(): void;
  };
}

/** The control a closed menu gives focus back to. */
const RETURN_FOCUS =
  "button, a[href], input, select, textarea, [contenteditable]:not([contenteditable='false']), [role='textbox'], [tabindex]:not([tabindex='-1'])";

/**
 * The rows the app's native menu shows, or null when a row has no text to show (a composed label
 * with no `ariaLabel`): the page then draws the menu.
 */
function nativeRows(items: readonly ContextMenuItem[]): NativeMenuRow[] | null {
  const rows: NativeMenuRow[] = [];
  for (const item of items) {
    const label = typeof item.label === "string" ? item.label : item.ariaLabel;
    // The legacy native rows carry no submenu: the page draws a menu that has one.
    if (!label || item.submenu) return null;
    if (item.separatorBefore) rows.push({ id: `separator:${item.id}`, label: "", separator: true });
    rows.push({
      id: item.id,
      label,
      ...(item.symbol ? { symbol: item.symbol } : {}),
      ...(item.disabled ? { disabled: true } : {}),
      ...(item.checked !== undefined ? { checked: item.checked } : {}),
    });
  }
  return rows;
}

/**
 * A point-anchored context menu for surfaces that do not use the shared Menu trigger.
 * It owns only the context-menu gesture; regular menus and selects should use `Menu`/`Select`.
 * A right-click over selected text keeps the host's native menu (Copy), unless `selection="menu"`.
 * The menu renders at the document root: a fixed popup inside an ancestor with a transform (or a
 * transform animation, such as a settings category's enter animation) is placed relative to that
 * ancestor, not the viewport, so it opened away from the pointer (cx-dmnf). Closing attempts to
 * restore the invoking control when it remains connected at the close turn; navigation actions
 * own any later focus changes. Like a native menu, it opens down and right of the pointer and
 * flips up or left where that would leave the window. The keyboard opens it too: Shift-F10 or the
 * context-menu key on a focused control inside the host opens it at that control's bottom start
 * corner, so every surface with a right-click menu has a keyboard path. In the app the menu is a
 * standard macOS menu the host draws (nativeMenu.ts); the page draws its own only without a host,
 * or when the host refuses.
 */
export function ContextMenu(props: ContextMenuProps) {
  const { items, children, className, asChild, native } = props;
  // A menu never opened draws only its host: its state, popups and subscriptions (the engine below)
  // mount on the first right-click or Shift-F10, which the engine then opens as it would have. A
  // settings search draws two menus per row; their engines cost its first key a few milliseconds.
  // A `native` menu keeps its engine from the start: whether it opens reads the host's popup state.
  const [awake, setAwake] = useState(native !== undefined);
  const engine = useRef<MenuHandlers | null>(null);
  const first = useRef<MenuOpening | null>(null);
  const hostKeyDown = (event: KeyboardEvent<Element>) =>
    engine.current ? engine.current.keyDown(event) : relayMenuKey(event, items, null);
  const hostContextMenu = (event: ReactMouseEvent<Element>) => {
    if (isPageHidden(event.currentTarget.ownerDocument)) return;
    if (engine.current) return engine.current.contextMenu(event);
    if (!opensOn(props, event)) return;
    event.preventDefault();
    first.current = {
      defaultPrevented: false,
      target: event.target,
      currentTarget: event.currentTarget,
      clientX: event.clientX,
      clientY: event.clientY,
      buttons: event.buttons,
      preventDefault: () => {},
      approved: true,
    };
    setAwake(true);
  };
  const rest = awake ? <ContextMenuEngine {...props} handlers={engine} first={first} /> : null;
  if (asChild && isValidElement(children)) {
    const child = children as ReactElement<{
      onKeyDown?(event: KeyboardEvent<Element>): void;
      onContextMenu?(event: ReactMouseEvent<Element>): void;
    }>;
    return (
      <>
        {/* Before the child, so the child's next sibling stays its own. */}
        {rest}
        {cloneElement(child, {
          onKeyDown: (event: KeyboardEvent<Element>) => {
            child.props.onKeyDown?.(event);
            hostKeyDown(event);
          },
          onContextMenu: (event: ReactMouseEvent<Element>) => {
            child.props.onContextMenu?.(event);
            hostContextMenu(event);
          },
        })}
      </>
    );
  }
  return (
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions
    <div className={cx("ui-context-menu-host", className)} onKeyDown={hostKeyDown} onContextMenu={hostContextMenu}>
      {children}
      {rest}
    </div>
  );
}

/** The right-click a menu opens on, as its host saw it (a dormant host keeps it for its engine). */
type MenuOpening = Pick<
  ReactMouseEvent<Element>,
  "defaultPrevented" | "target" | "currentTarget" | "clientX" | "clientY" | "buttons" | "preventDefault"
> & {
  /** The dormant host already took this right-click (it kept the browser's menu away): the engine
   * opens on it without asking again, so the click never ends with no menu at all. */
  approved?: boolean;
};

/** An engine's handlers for its host's right-click and keys. */
type MenuHandlers = {
  keyDown(event: KeyboardEvent<Element>): void;
  contextMenu(event: MenuOpening): void;
};

/** Whether a right-click opens the menu, before the host's popup state is read. */
function opensOn(
  { items, targets, selection, ignore }: Pick<ContextMenuProps, "items" | "targets" | "selection" | "ignore">,
  event: MenuOpening,
): boolean {
  // A menu inside this host already took the right-click (its own item's Hide, inside a
  // row's Show); a host with no items keeps the default.
  if (event.defaultPrevented || items.length === 0) return false;
  if (targets === "own" && !(event.target instanceof Node && event.currentTarget.contains(event.target))) return false;
  if (selection !== "menu" && window.getSelection()?.isCollapsed === false) return false;
  if (ignore && event.target instanceof Element && event.target.closest(ignore)) return false;
  return true;
}

/** The host has no role of its own: it relays Shift-F10 (and the context-menu key) from the focusable
 * control inside it as a right-click at the control's bottom start corner. */
function relayMenuKey(event: KeyboardEvent<Element>, items: readonly ContextMenuItem[], open: HTMLElement | null) {
  if (event.defaultPrevented || items.length === 0) return;
  if (!(event.key === "ContextMenu" || (event.key === "F10" && event.shiftKey))) return;
  const target = event.target instanceof Element ? event.target : null;
  // A key in the open menu (a portal, so React passes it up here) is the menu's own.
  if (!target || open?.contains(target) || isPageHidden(target.ownerDocument)) return;
  event.preventDefault();
  // The same path as a right-click at the control's bottom start corner: a host that learns
  // the menu's subject from its own contextmenu capture handler sees this open too, and the
  // selection, `ignore` and `targets` rules apply alike.
  const rect = target.getBoundingClientRect();
  const rtl = getComputedStyle(target).direction === "rtl";
  target.dispatchEvent(
    new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: rtl ? rect.right : rect.left,
      clientY: rect.bottom,
    }),
  );
}

/** A context menu's state, popups and rows: mounted by its host on the first open, then kept. */
function ContextMenuEngine({
  items,
  popupClassName,
  selection,
  onOpen,
  ignore,
  targets,
  native,
  handlers,
  first,
}: ContextMenuProps & { handlers: RefObject<MenuHandlers | null>; first: RefObject<MenuOpening | null> }) {
  const [point, setPoint] = useState<{ x: number; y: number } | null>(null);
  const [nativeAnchor, setNativeAnchor] = useState<AnchorBox | null>(null);
  const [nativeOpen, setNativeOpen] = useState(false);
  const [pendingLegacy, setPendingLegacy] = useState<{ at: { x: number; y: number }; requestId: number } | null>(null);
  // Which side of the pointer the host's panel opens on: up when the page has no room below it.
  const [nativeSide, setNativeSide] = useState<"top" | "bottom">("bottom");
  const [active, setActive] = useState(0);
  const returnFocus = useRef<HTMLElement | null>(null);
  // The right-clicked thing stays lit while its menu is open, and its row keeps its actions shown
  // (ui/popupWithin.ts); every close path and unmount clears both.
  const [popupTarget] = useState(popupOpener);
  const openMark = useRef<HTMLSpanElement | null>(null);
  const nativeRequest = useRef(0);
  // Follows the press a right-click opened the menu on, to its release (pressRelease.ts).
  const heldPress = useRef<(() => void) | null>(null);
  const menu = useRef<HTMLDivElement | null>(null);
  const host = usePopupHost();
  const nativePopup = useNativePopup({
    open: nativeOpen && native !== undefined,
    model: native?.model
      ? // Flip up only from the default "bottom"; a side the caller chose is theirs.
        { ...native.model, side: popupSide(native.model.side, nativeSide) }
      : { side: "bottom", align: "start", width: 0, rows: [] },
    anchor: () => nativeAnchor,
    onEvent: (event) => {
      const action = event.type === "pick" && native ? popupAction(native.model, event.id) : undefined;
      const item = event.id ? items.find((candidate) => candidate.id === event.id) : undefined;
      native?.onEvent?.(event, item);
      if (action && item && !item.disabled) {
        item.onSelect();
      }
      if (action && !action.keepOpen) close();
    },
    onDismiss: (reason) => {
      // The host never drew the rows (an older app, a stand-in bridge): the page draws its own menu
      // where the right-click was, as when the legacy native menu is refused.
      const anchor = reason === "refused" ? nativeAnchor?.getBoundingClientRect() : undefined;
      if (anchor) {
        setNativeOpen(false);
        setPoint({ x: anchor.left, y: anchor.top });
        return;
      }
      close();
      native?.onDismiss?.();
    },
  });
  const [shown, setShown] = useState<HTMLDivElement | null>(null);
  const edges = useScrollEdges();
  const keep = useCallback((node: HTMLDivElement | null) => {
    menu.current = node;
    setShown(node);
  }, []);
  // Opens at its final size and keeps it while data arrives (popupSettle.ts).
  const attach = usePopupSettle<HTMLDivElement>(keep);
  useEffect(
    () => () => {
      heldPress.current?.();
      nativeRequest.current += 1;
      popupTarget.close();
    },
    [popupTarget],
  );
  const anchor = useMemo(() => point && pointerAnchor(point.x, point.y), [point]);
  const place = usePointerMenuPosition(shown, anchor, shown?.parentElement);
  const placed = place !== null;
  // No room above or below the pointer in the page: past the window's edge, as a Mac context menu
  // (popupHost.ts). The side is the one the measured placement chose, so the host's panel opens up when
  // the page's own menu would.
  useEscapingPopup(host, shown, () => anchor, {
    side: place?.side ?? "bottom",
    align: "start",
    gap: 0,
    shell: "self",
  });
  useLayoutEffect(() => {
    if (placed && menu.current && !isPageHidden(menu.current.ownerDocument)) menu.current.focus();
  }, [placed, point]);
  // The experiments' arms (a Settings flip redraws live); they shape only the page-drawn menu.
  const look = useExperimentArm(menuStyleV2);
  const states = useExperimentArm(menuRowStates);
  // The rows in the order they draw: v2 moves destructive rows last and gives every row of a group
  // with an icon its icon slot; off draws them as given.
  const rows: ArrangedRow<ContextMenuItem>[] =
    look === "off" || !point
      ? items.map((item) => ({
          item,
          separatorBefore: Boolean(item.separatorBefore),
          iconSlot: Boolean(item.icon),
        }))
      : arrangeMenuRows(items);
  const enabled: ContextMenuItem[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const item = rows[i]!.item;
    if (!item.disabled) enabled.push(item);
  }
  // The open submenu's row, and whether the keys move in it.
  const [openSub, setOpenSub] = useState<string | null>(null);
  const [inSub, setInSub] = useState(false);
  const [subActive, setSubActive] = useState(0);
  let subItem: ContextMenuItem | undefined;
  if (openSub) {
    for (let i = 0; i < enabled.length; i += 1) {
      const item = enabled[i]!;
      if (item.id === openSub && item.submenu) {
        subItem = item;
        break;
      }
    }
  }
  const subEnabled: ContextMenuItem[] = [];
  if (subItem?.submenu) {
    for (let i = 0; i < subItem.submenu.length; i += 1) {
      const item = subItem.submenu[i]!;
      if (!item.disabled) subEnabled.push(item);
    }
  }
  // The async row whose work runs (menu-row-states): the menu waits, the row spins.
  const [pending, setPending] = useState<string | null>(null);
  const pendingRun = useRef(0);
  const rejectedActivation = useRef<"Enter" | " " | null>(null);
  const openSubmenu = (item: ContextMenuItem, keys: boolean) => {
    setOpenSub(item.id);
    setInSub(keys);
    setSubActive(0);
  };
  const close = (restoreFocus = false) => {
    heldPress.current?.();
    heldPress.current = null;
    rejectedActivation.current = null;
    nativeRequest.current += 1;
    pendingRun.current += 1;
    setPending(null);
    setOpenSub(null);
    setInSub(false);
    setPoint(null);
    setNativeOpen(false);
    setPendingLegacy(null);
    popupTarget.close();
    const target = returnFocus.current;
    returnFocus.current = null;
    if (restoreFocus && target?.isConnected) target.focus({ preventScroll: true });
  };
  const run = (item: ContextMenuItem | undefined) => {
    if (!item || item.disabled || pending !== null) return;
    if (item.submenu) {
      openSubmenu(item, true);
      return;
    }
    // Keep the opener across the action. The action may remove or replace it (for example, a
    // sidebar row's Close action), so restoring before `onSelect` would focus a node that is about
    // to disappear. Restore only when the action did not deliberately move focus elsewhere.
    const target = returnFocus.current;
    const restore = () =>
      queueMicrotask(() => {
        if (!target?.isConnected) return;
        const focused = document.activeElement;
        if (focused && focused !== document.body && focused !== document.documentElement) return;
        target.focus({ preventScroll: true });
      });
    if (item.async && states !== "off") {
      // The row's work runs with the menu open, at its size; the menu closes when it settles,
      // unless it closed (Escape, a click away) or opened again first.
      const result: unknown = item.onSelect();
      if (isThenable(result)) {
        const runId = ++pendingRun.current;
        setPending(item.id);
        const settle = () => {
          if (pendingRun.current !== runId) return;
          close();
          restore();
        };
        result.then(settle, settle);
        return;
      }
      close();
      restore();
      return;
    }
    close();
    item.onSelect();
    restore();
  };
  const onItemClick = (event: ReactMouseEvent<HTMLButtonElement>, item: ContextMenuItem) => {
    const rejectedKey = rejectedActivation.current;
    rejectedActivation.current = null;
    if (
      event.detail === 0 &&
      (rejectedKey !== null || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey)
    ) {
      return;
    }
    run(item);
  };
  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>, restoreFocus = false) => {
    if (
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey
    ) {
      if (
        !event.defaultPrevented &&
        (event.key === "Enter" || event.key === " ") &&
        event.target instanceof Element &&
        event.target.closest("button")
      ) {
        // Suppress the browser's synthesized detail === 0 click on a focused menuitem button.
        rejectedActivation.current = event.key;
      }
      return;
    }
    rejectedActivation.current = null;
    if (subItem && inSub && event.key !== "Escape" && event.key !== "ArrowLeft") {
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        event.preventDefault();
        if (subEnabled.length === 0) return;
        setSubActive((index) => (index + (event.key === "ArrowDown" ? 1 : -1) + subEnabled.length) % subEnabled.length);
      } else if (event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        run(subEnabled[subActive]);
      }
      return;
    }
    if (subItem && (event.key === "ArrowLeft" || (event.key === "Escape" && inSub))) {
      // Back to the row that opened the submenu (Escape closes one level, as a menu does).
      event.preventDefault();
      setOpenSub(null);
      setInSub(false);
      return;
    }
    if (event.key === "ArrowRight" && enabled[active]?.submenu) {
      event.preventDefault();
      openSubmenu(enabled[active]!, true);
      return;
    }
    if (event.key === "Escape") {
      event.preventDefault();
      close(restoreFocus);
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      if (enabled.length === 0) return;
      event.preventDefault();
      setOpenSub(null);
      setActive((index) => (index + (event.key === "ArrowDown" ? 1 : -1) + enabled.length) % enabled.length);
    } else if (event.key === "Home" || event.key === "End") {
      if (enabled.length === 0) return;
      event.preventDefault();
      setActive(event.key === "Home" ? 0 : enabled.length - 1);
    } else if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      run(enabled[active]);
    }
  };
  const hostKeyDown = (event: KeyboardEvent<Element>) => relayMenuKey(event, items, menu.current);
  const hostContextMenu = (event: MenuOpening) => {
    if (isPageHidden(event.currentTarget.ownerDocument)) return;
    if (event.approved ? items.length === 0 : !opensOn({ items, targets, selection, ignore }, event)) return;
    const target = event.target instanceof Element ? event.target : null;
    // Find the invoking HTML surface even when the pointer is over a nested SVG. The
    // popup itself anchors at the pointer, preserving the context-menu gesture.
    let nativeAnchor = target;
    while (nativeAnchor && !(nativeAnchor instanceof HTMLElement)) nativeAnchor = nativeAnchor.parentElement;
    const nativeTarget = nativeAnchor instanceof HTMLElement ? nativeAnchor : null;
    if (native && nativePopup.available && !nativeTarget) return;
    event.preventDefault();
    onOpen?.({ target: event.target, clientX: event.clientX, clientY: event.clientY, buttons: event.buttons });
    popupTarget.close();
    setPoint(null);
    const requestId = nativeRequest.current + 1;
    nativeRequest.current = requestId;
    setNativeOpen(true);
    setActive(0);
    setOpenSub(null);
    setInSub(false);
    const opener = target?.closest<HTMLElement>(RETURN_FOCUS) ?? null;
    if (opener) popupTarget.open(opener);
    returnFocus.current = opener;
    const at = { x: event.clientX, y: event.clientY };
    // A Mac sends contextmenu on the press: while it is held, dragging onto a row of the page-drawn
    // menu and releasing picks it, as in a Mac context menu (Lawrence via Leo, 2026-11-17). When the
    // App draws the menu, its panel follows the press itself (NativePopupHost).
    heldPress.current?.();
    heldPress.current =
      (event.buttons & 3) !== 0
        ? trackHeldMenuRelease(
            event.currentTarget.ownerDocument,
            event,
            () => menu.current,
            () => {
              if (menu.current) close(true);
            },
          )
        : null;
    if (native && nativePopup.available) {
      setNativeSide(opensUp(at.y, native.model.rows.length) ? "top" : "bottom");
      setNativeAnchor(pointerAnchor(at.x, at.y));
      setNativeOpen(true);
      return;
    }
    if (nativeMenu()) {
      setPendingLegacy({ at, requestId });
      return;
    }
    setNativeOpen(false);
    setPoint(at);
  };
  const latestLegacy = useRef({ items, run, close });
  useLayoutEffect(() => {
    latestLegacy.current = { items, run, close };
  });
  useLayoutEffect(() => {
    if (!pendingLegacy) return;
    const { at, requestId } = pendingLegacy;
    setPendingLegacy(null);
    if (nativeRequest.current !== requestId) return;
    const legacyMenu = nativeMenu();
    const { items: currentItems, run: runItem, close: closeMenu } = latestLegacy.current;
    const rows = legacyMenu && nativeRows(currentItems);
    if (!legacyMenu || !rows) {
      setNativeOpen(false);
      setPoint(at);
      return;
    }
    // The rows after onOpen's state committed: the menu runs the one chosen from them.
    const shown = currentItems;
    legacyMenu({ items: rows, point: at }).then(
      (reply) => {
        if (nativeRequest.current !== requestId) return;
        // An older legacy bridge can acknowledge an unknown method with a successful null
        // value. That is not a native-menu dismissal (`{ picked: null }`); fall back to the
        // page menu so a right-click never disappears without an actionable surface.
        if (!hasNativeMenuPick(reply)) {
          setNativeOpen(false);
          setPoint(at);
          return;
        }
        const chosen = shown.find((item) => item.id === pickedId(reply));
        if (chosen) runItem(chosen);
        else closeMenu(true);
      },
      // A host without the native menu (an older app): the page draws it.
      () => {
        if (nativeRequest.current !== requestId) return;
        setNativeOpen(false);
        setPoint(at);
      },
    );
  }, [pendingLegacy]);
  // The open menu's mark where this menu sits (the hidden span below), for its row.
  const menuOpen = point !== null || nativeOpen;
  useLayoutEffect(() => (menuOpen ? markPopupWithin(openMark.current) : undefined), [menuOpen]);
  useEffect(() => {
    if (!menuOpen) return;
    const doc = openMark.current?.ownerDocument ?? document;
    return onPageVisibilityChange((hidden) => {
      if (hidden) latestLegacy.current.close(false);
    }, doc);
  }, [menuOpen]);
  const reasonId = useId();
  // The arms on the menu's root (and a submenu's): popupSurface.css styles each. Off draws none.
  const menuArms = {
    ...(look === "off" ? {} : { "data-menu-style": look }),
    ...(states === "off" ? {} : { "data-menu-states": states }),
  };
  const subRows = (submenu: readonly ContextMenuItem[]): ArrangedRow<ContextMenuItem>[] =>
    look === "off"
      ? submenu.map((item) => ({
          item,
          separatorBefore: Boolean(item.separatorBefore),
          iconSlot: Boolean(item.icon),
        }))
      : arrangeMenuRows(submenu);
  // A row's state under menu-row-states: a submenu row says so; an async row is busy while it runs.
  const rowStateProps = (item: ContextMenuItem) => ({
    ...(item.submenu ? { "aria-haspopup": "menu" as const, "aria-expanded": subItem === item } : {}),
    ...(states !== "off" && pending === item.id ? { "aria-busy": true, "data-pending": "" } : {}),
    ...(states !== "off" && item.disabled && item.reason ? { "aria-describedby": `${reasonId}-${item.id}` } : {}),
  });
  const rowContent = (item: ContextMenuItem, iconSlot: boolean) => {
    const label = typeof item.label === "string" ? <span className="ui-menu-label">{item.label}</span> : item.label;
    const reason = states !== "off" && item.disabled && item.reason;
    return (
      <>
        {/* A text label truncates with its full text as a tooltip; a composed label
          (text plus a shortcut) keeps its own flex layout. */}
        {/* A toggle's check sits on the menu's state column and an icon in the
          14 box at the leading (popupSurface.css, "EVERY MENU ON ONE GRID"), so
          checked, unchecked and plain rows start their text on one line. */}
        {item.checked !== undefined ? (
          <span className="ui-menu-check" aria-hidden="true">
            {item.checked ? <MenuCheckGlyph /> : null}
          </span>
        ) : null}
        {(look === "off" ? item.icon : iconSlot) ? (
          <span className="ui-menu-icon" aria-hidden="true">
            {item.icon}
          </span>
        ) : null}
        {reason ? (
          // The label and, under it, why the row is disabled (one line, amber).
          <span className="ui-menu-text">
            {label}
            <span className="ui-menu-reason" id={`${reasonId}-${item.id}`}>
              {reason}
            </span>
          </span>
        ) : (
          label
        )}
        {item.shortcut ? <span className="ui-menu-shortcut">{item.shortcut}</span> : null}
        {/* The async row's trailing slot, reserved from the start so its spinner moves nothing. */}
        {states !== "off" && item.async ? (
          <span className="ui-menu-async" aria-hidden="true">
            {pending === item.id ? <Spinner size={12} loading className="ui-menu-spinner" /> : null}
          </span>
        ) : null}
        {item.submenu ? <span className="ui-submenu-chevron" aria-hidden="true" /> : null}
      </>
    );
  };
  const rest = (
    <>
      <span ref={openMark} aria-hidden="true" hidden data-popup-open={menuOpen ? "" : undefined} />
      {point
        ? createPortal(
            // Placement is inline, not only in ui.css: a host that does not load ui.css (the agent
            // pane) still opens the menu at the pointer above the page (cx-j4sd).
            <div
              className="ui-context-menu-backdrop"
              style={{ position: "fixed", inset: 0, zIndex: "var(--layer-dropdown)" }}
              // A right-click (or Control-click) comes as pointerdown then contextmenu: closing on its
              // pointerdown would take the backdrop away before contextmenu, and the browser's menu
              // would open. Every other press (a click, a middle click) has no contextmenu after it.
              onPointerDown={(event) => {
                if (event.button !== 2 && !(event.button === 0 && event.ctrlKey)) close(true);
              }}
              // A right-click on the open menu or its backdrop stays here: the browser's own menu
              // would open over it, and under `asChild` no host above the portal takes the event.
              // On the backdrop it closes the menu, as a click there does.
              onContextMenu={(event) => {
                event.preventDefault();
                event.stopPropagation();
                if (event.target === event.currentTarget) close(true);
              }}
            >
              <div
                ref={attach}
                data-pointer-menu=""
                className={cx("ui-popup ui-glass ui-context-menu ui-popup-scroll-shell", popupClassName)}
                role="menu"
                // The App's menu glass under the page, as ui/Menu's popups (ui/glass/hostGlass.ts).
                data-host-glass="menu"
                data-host-glass-cover=""
                data-focus-ring="rows"
                tabIndex={-1}
                {...menuArms}
                style={{
                  position: "absolute",
                  minWidth: "min(180px, 100%)",
                  maxWidth: "min(360px, 100%)",
                  maxHeight: "100%",
                  width: "max-content",
                  left: place?.left ?? point.x,
                  top: place?.top ?? point.y,
                  visibility: place ? undefined : "hidden",
                }}
                onPointerDown={(event) => {
                  rejectedActivation.current = null;
                  event.stopPropagation();
                }}
                onKeyUp={(event) => {
                  if (event.key === "Enter" && rejectedActivation.current === "Enter") {
                    rejectedActivation.current = null;
                  }
                }}
                onBlur={(event) => {
                  if (!event.currentTarget.contains(event.relatedTarget as Node | null)) {
                    rejectedActivation.current = null;
                  }
                }}
                onKeyDown={(event) => {
                  if (event.key === "Escape") {
                    onKeyDown(event, true);
                    return;
                  }
                  onKeyDown(event);
                }}
              >
                <div ref={edges} className="ui-popup-scroll ui-scroll-edge-fade">
                  {rows.map(({ item, separatorBefore, iconSlot }) => (
                    <div key={item.id} role="none">
                      {separatorBefore ? <hr className="ui-separator" /> : null}
                      <SubmenuHost on={Boolean(item.submenu)}>
                        <button
                          type="button"
                          role={item.checked === undefined ? "menuitem" : "menuitemcheckbox"}
                          aria-checked={item.checked}
                          className={cx("ui-menu-item", item.destructive && "ui-menu-item-destructive")}
                          disabled={item.disabled}
                          aria-label={item.ariaLabel ?? (typeof item.label === "string" ? item.label : undefined)}
                          {...rowStateProps(item)}
                          onPointerEnter={() => {
                            if (item.disabled) return;
                            setActive(Math.max(0, enabled.indexOf(item)));
                            // Hovering a row opens its submenu, another row closes it.
                            if (item.submenu) openSubmenu(item, false);
                            else if (openSub !== null) setOpenSub(null);
                          }}
                          data-highlighted={enabled[active] === item ? "" : undefined}
                          onClick={(event) => onItemClick(event, item)}
                        >
                          {rowContent(item, iconSlot)}
                        </button>
                        {item.submenu && subItem === item ? (
                          <div
                            // one-material-allow: a submenu is a floating menu of its own beside its parent, not a control on the parent's glass; the parent's tree holds it for hover and focus
                            className={cx("ui-popup ui-glass ui-context-menu ui-context-submenu", popupClassName)}
                            role="menu"
                            aria-label={item.ariaLabel ?? (typeof item.label === "string" ? item.label : undefined)}
                            data-host-glass="menu"
                            data-host-glass-cover=""
                            data-focus-ring="rows"
                            {...menuArms}
                          >
                            {subRows(item.submenu).map(
                              ({ item: sub, separatorBefore: subSeparator, iconSlot: subIcon }) => (
                                <div key={sub.id} role="none">
                                  {subSeparator ? <hr className="ui-separator" /> : null}
                                  <button
                                    type="button"
                                    role={sub.checked === undefined ? "menuitem" : "menuitemcheckbox"}
                                    aria-checked={sub.checked}
                                    className={cx("ui-menu-item", sub.destructive && "ui-menu-item-destructive")}
                                    disabled={sub.disabled}
                                    aria-label={
                                      sub.ariaLabel ?? (typeof sub.label === "string" ? sub.label : undefined)
                                    }
                                    {...rowStateProps(sub)}
                                    onPointerEnter={() => {
                                      if (sub.disabled) return;
                                      setInSub(true);
                                      setSubActive(Math.max(0, subEnabled.indexOf(sub)));
                                    }}
                                    data-highlighted={inSub && subEnabled[subActive] === sub ? "" : undefined}
                                    onClick={(event) => onItemClick(event, sub)}
                                  >
                                    {rowContent(sub, subIcon)}
                                  </button>
                                </div>
                              ),
                            )}
                          </div>
                        ) : null}
                      </SubmenuHost>
                    </div>
                  ))}
                </div>
              </div>
            </div>,
            document.body,
          )
        : null}
    </>
  );
  // The host's handlers are this engine's while it is mounted; the right-click that woke it opens it.
  useLayoutEffect(() => {
    handlers.current = { keyDown: hostKeyDown, contextMenu: hostContextMenu };
  });
  useLayoutEffect(() => {
    const opening = first.current;
    first.current = null;
    if (opening) handlers.current?.contextMenu(opening);
    return () => {
      handlers.current = null;
    };
  }, [first, handlers]);
  return rest;
}

/// A submenu row's box, the containing block its submenu panel places itself in (popupSurface.css);
/// any other row draws as it did, with no box.
function SubmenuHost({ on, children }: { on: boolean; children: ReactNode }) {
  if (!on) return children;
  return (
    <div role="none" className="ui-context-submenu-host">
      {children}
    </div>
  );
}
