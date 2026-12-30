// Menus over Base UI Menu: a menu button, items, check and radio items, groups, separators and
// submenus. Base UI owns roles, focus, arrows (direction-aware), typeahead and Escape per level.
import { PopupResizeGrips, type PopupResizeOptions } from "./PopupResize";
import {
  createContext,
  use,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ComponentProps,
  type FocusEvent,
  type KeyboardEvent,
  type MouseEvent,
  type PointerEvent,
  type ReactNode,
  type RefObject,
  useMemo,
} from "react";
import { Menu as BaseMenu } from "@base-ui/react/menu";
import { useOverlayPosition, usePopupHost, usePortalContainer } from "./UiProvider";
import { useClosesWhenSurfaceHidden } from "./surfaceHidden";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";
import { useEscapingPopup, type AnchorBox } from "./popupHost";
import { useNativePopup, type NativePopupDescription, type NativePopupEvent } from "./nativePopup";
import { popupAction } from "./popupDescriptors";
import { cx } from "./cx";
import { Spinner } from "../agent-session/acpmux/conversation/Spinner";
import { KeyHint } from "./KeyHint";
import { MenuCheckGlyph } from "./MenuCheckGlyph";
import { useScrollEdges } from "./scrollEdges";
import { usePointerMenuPosition } from "./pointerMenuPosition";
import { UI_ANCHOR_GAP } from "./anchor";
import { popupCollision, type UiPopupFlip } from "./openSide";
import { usePopupPadding } from "./popupInset";
import { isMousePress, trackPressRelease } from "./pressRelease";
import { focusAfterEscape } from "./escapeFocus";
import { focusRoute } from "./focusRoute";
import { focusWithRing } from "./focusWithRing";
import { useNativeFinalFocus } from "./useNativeFinalFocus";
import { markPopupWithin } from "./popupWithin";
import { usePopupSettle } from "./popupSettle";
import { useExperimentArm } from "../experiments/useExperimentArm";
import { MENU_V2_INSET, menuStyleV2, type MenuStyleArm } from "./menuStyleV2.experiment";
import { isThenable } from "./menuArrange";
import { menuRowStates, type MenuRowStatesArm } from "./menuRowStates.experiment";

export interface MenuProps {
  open?: boolean;
  /** Optional declarative rows for WebPopupHost. When supplied, no popup rows mount in the page. */
  native?: {
    model: NativePopupDescription;
    onEvent?(event: NativePopupEvent): void;
    onDismiss?(): void;
    /** The host refused to draw the rows; when set, the menu stays open for the owner's fallback. */
    onRefused?(): void;
  };
  onOpenChange?(open: boolean): void;
  onOpenChangeComplete?(open: boolean): void;
  children: ReactNode;
}

const POINTER_SLOP = 4;
type PointerSession = { pointerId: number; x: number; y: number; moved: boolean; handled: boolean };
/** What a row asks of its menu: one object for the menu's life (MenuRowContext), so a menu that draws
 * again does not draw every mounted row again; only a row whose own props changed does. */
interface MenuRowActions {
  movePointer(event: PointerEvent<HTMLElement>): void;
  /** `keepOpen`: the row shows or hides rows of its own menu (`MenuItem` `closeOnClick={false}`). */
  activatePointer(event: PointerEvent<HTMLElement>, activate: () => void, keepOpen?: boolean): boolean;
  endPointer(): void;
  /** Closes the menu (an async row whose work settled, menu-row-states). */
  close(): void;
}
interface MenuStateValue {
  isOpen: boolean;
  /** Its page is hidden under another: the popup is not drawn (surfaceHidden.ts). */
  surfaceHidden: boolean;
  nativeAvailable: boolean;
}
interface MenuActionsValue {
  /** The menu button ref for pointer-menu anchoring; mutated only through setTrigger. */
  readonly triggerRef: RefObject<HTMLButtonElement | null>;
  /** Updates the menu button ref, where Escape hands the keyboard back. */
  setTrigger(node: HTMLButtonElement | null): void;
  getTrigger(): HTMLButtonElement | null;
  /** What had focus when the menu opened, where a pointer close puts it back. */
  getOpener(): Element | null;
  /** The last input in the open menu was a key (Base UI's close type names how it opened). */
  setKeyed(value: boolean): void;
  isKeyed(): boolean;
  beginPointer(event: PointerEvent<HTMLElement>): void;
  /** Whether a mouse press already opened or closed the menu on its pointerdown (once per press). */
  takePress(): boolean;
}
const MenuStateContext = createContext<MenuStateValue | null>(null);
const MenuActionsContext = createContext<MenuActionsValue | null>(null);
const MenuRowContext = createContext<MenuRowActions | null>(null);

/** A menu: a `MenuButton` and a `MenuPopup`. Non-modal, so the page keeps scrolling. */
export function Menu({ open, onOpenChange, onOpenChangeComplete, native, children }: MenuProps) {
  const [internalOpen, setInternalOpen] = useState(open ?? false);
  const session = useRef<PointerSession | null>(null);
  const pointerCleanup = useRef<(() => void) | null>(null);
  const trigger = useRef<HTMLButtonElement | null>(null);
  const opener = useRef<Element | null>(null);
  const keyed = useRef(false);
  const captured = useRef(false);
  // Set by a mouse press that opened or closed the menu on its pointerdown; the press's mousedown
  // takes it (MenuButton).
  const pressed = useRef(false);
  const isOpen = open ?? internalOpen;
  const nativePopup = useNativePopup({
    open: isOpen && native !== undefined,
    model: native?.model ?? { side: "bottom", align: "start", width: 0, rows: [] },
    anchor: () => trigger.current,
    onEvent: (event) => {
      const action = event.type === "pick" && native ? popupAction(native.model, event.id) : undefined;
      native?.onEvent?.(event);
      if (action && !action.keepOpen) setMenuOpen(false);
    },
    onDismiss: (reason) => {
      if (reason === "refused" && native?.onRefused) return native.onRefused();
      if (open === undefined) setInternalOpen(false);
      onOpenChange?.(false);
      native?.onDismiss?.();
    },
  });
  const setMenuOpen = (next: boolean) => {
    if (next && !isOpen) {
      opener.current = trigger.current?.ownerDocument.activeElement ?? null;
      keyed.current = false;
      captured.current = true;
    }
    if (open === undefined) setInternalOpen(next);
    onOpenChange?.(next);
  };
  const nativeAvailable = native !== undefined && nativePopup.available;
  // A page hidden under another keeps its state but not its portal: the menu shows closed there and
  // closes once the page shows (surfaceHidden.ts).
  const surfaceHidden = useClosesWhenSurfaceHidden(isOpen, () => setMenuOpen(false));
  // Read when a trigger or row acts, so context action objects stay referentially stable across renders.
  const latest = useRef({
    isOpen,
    nativeAvailable,
    setMenuOpen,
  });
  useLayoutEffect(() => {
    latest.current = { isOpen, nativeAvailable, setMenuOpen };
  });
  const [rowActions] = useState<MenuRowActions>(() => ({
    movePointer(event) {
      const current = session.current;
      if (!current || current.pointerId !== event.pointerId) return;
      if (!current.moved)
        current.moved = Math.hypot(event.clientX - current.x, event.clientY - current.y) >= POINTER_SLOP;
    },
    activatePointer(event, activate, keepOpen) {
      const current = session.current;
      if (!current || current.pointerId !== event.pointerId || !current.moved) return false;
      if (current.handled) return true;
      current.handled = true;
      activate();
      if (!keepOpen) latest.current.setMenuOpen(false);
      return true;
    },
    endPointer() {
      // Pointerup is handled by the press session's document listener (pressRelease.ts) so the row
      // remains selectable while the original trigger still owns pointer capture.
    },
    close() {
      latest.current.setMenuOpen(false);
    },
  }));
  const [menuActions] = useState<MenuActionsValue>(() => ({
    triggerRef: trigger,
    setTrigger(node) {
      trigger.current = node;
    },
    getTrigger() {
      return trigger.current;
    },
    getOpener() {
      return opener.current;
    },
    setKeyed(value) {
      keyed.current = value;
    },
    isKeyed() {
      return keyed.current;
    },
    beginPointer(event) {
      pressed.current = false;
      if (!isMousePress(event)) return;
      pressed.current = true;
      const { isOpen: wasOpen, nativeAvailable: isNative, setMenuOpen: setOpenNow } = latest.current;
      pointerCleanup.current?.();
      pointerCleanup.current = null;
      session.current = null;
      // A mouse press on an open trigger is a toggle. Base UI's click handler would
      // otherwise see the outside press close the menu and reopen it on the same click.
      if (wasOpen) {
        setOpenNow(false);
        return;
      }
      session.current = {
        pointerId: event.pointerId,
        x: event.clientX,
        y: event.clientY,
        moved: false,
        handled: false,
      };
      setOpenNow(true);
      // The App draws this menu (a native popup): its panel follows the held press and picks the
      // row the release lands on (NativePopupHost's press-release). The page sees only that
      // release; a page row under the panel must not run, and the menu must not close on it.
      if (isNative) {
        session.current = null;
        return;
      }
      pointerCleanup.current = trackPressRelease(event, {
        hover: (row) => row.focus({ preventScroll: true }),
        // Base UI items act on the click.
        pick: (row, event) => {
          const View = row.ownerDocument.defaultView!.MouseEvent;
          row.dispatchEvent(
            new View("click", {
              bubbles: true,
              cancelable: true,
              altKey: event.altKey,
              ctrlKey: event.ctrlKey,
              metaKey: event.metaKey,
              shiftKey: event.shiftKey,
              clientX: event.clientX,
              clientY: event.clientY,
              button: event.button,
            }),
          );
        },
        // A row that keeps its menu open (`MenuItem` `closeOnClick={false}`) keeps it open here too.
        picked: (row) => {
          if (!row.hasAttribute("data-keeps-open")) latest.current.setMenuOpen(false);
        },
        close: () => latest.current.setMenuOpen(false),
        end: () => {
          pointerCleanup.current = null;
          session.current = null;
        },
      });
    },
    takePress() {
      const taken = pressed.current;
      pressed.current = false;
      return taken;
    },
  }));
  const menuState = useMemo<MenuStateValue>(
    () => ({ isOpen, surfaceHidden, nativeAvailable }),
    [isOpen, surfaceHidden, nativeAvailable],
  );
  // A menu opened through `open` (automation, a parent's state) skips setMenuOpen: record what has
  // focus now, unless the popup already took it, so a close never returns to a past session's opener.
  useLayoutEffect(() => {
    if (!isOpen) {
      captured.current = false;
      return;
    }
    if (captured.current) return;
    captured.current = true;
    keyed.current = false;
    const active = trigger.current?.ownerDocument.activeElement ?? null;
    opener.current = active?.closest(".ui-popup") ? null : active;
  }, [isOpen]);
  return (
    <MenuStateContext value={menuState}>
      <MenuActionsContext value={menuActions}>
        <MenuRowContext value={rowActions}>
          <BaseMenu.Root
            modal={false}
            // Closed while its page is hidden, so it never draws again as a closing menu (surfaceHidden.ts).
            open={isOpen && !surfaceHidden}
            onOpenChange={setMenuOpen}
            onOpenChangeComplete={onOpenChangeComplete}
          >
            {children}
          </BaseMenu.Root>
        </MenuRowContext>
      </MenuActionsContext>
    </MenuStateContext>
  );
}

export interface MenuButtonProps {
  className?: string;
  /** The accessible name when the button shows only an icon. */
  label?: string;
  /** The hover tooltip (the page's title tooltips show it). */
  title?: string;
  disabled?: boolean;
  "aria-disabled"?: boolean;
  "aria-haspopup"?: "menu" | "listbox" | "dialog";
  "aria-labelledby"?: string;
  /** The name automation finds the menu by (`button[data-menu]`), whatever the UI language. */
  "data-menu"?: string;
  /** The keycaps of the shortcut that opens it, drawn after the tooltip (ui/titleTooltips.ts). */
  "data-tooltip-shortcut"?: string | undefined;
  /** Also holds the button, for a caller that anchors other UI to it. */
  buttonRef?: RefObject<HTMLButtonElement | null>;
  /** A field-like trigger (a select, a host field): its menu opens as wide as it (`matchTrigger`). */
  fieldTrigger?: boolean;
  /** With the `ui-btn` class: a `Button`'s variant and size, so the trigger takes its hover, press
   *  and open fills (controls.css). */
  variant?: "ghost" | "subtle" | "solid";
  size?: "sm" | "md" | "lg";
  children: ReactNode;
}

export function MenuButton({
  className,
  label,
  title,
  disabled,
  "aria-disabled": ariaDisabled,
  "aria-haspopup": ariaHasPopup,
  "aria-labelledby": ariaLabelledBy,
  "data-menu": dataMenu,
  "data-tooltip-shortcut": tooltipShortcut,
  buttonRef,
  fieldTrigger,
  variant,
  size,
  children,
}: MenuButtonProps) {
  const menuState = use(MenuStateContext);
  const menuActions = use(MenuActionsContext);
  const self = useRef<HTMLButtonElement | null>(null);
  const isOpen = !!menuState?.isOpen;
  // While open, its row keeps its actions shown (ui/popupWithin.ts), in the frame its
  // `data-popup-open` lands; cleared on close and on unmount.
  useLayoutEffect(() => (isOpen ? markPopupWithin(self.current) : undefined), [isOpen]);
  // menu-row-states "on": the open trigger takes the panel's fill (popupSurface.css).
  const joined = useExperimentArm(menuRowStates) === "on";
  return (
    <BaseMenu.Trigger
      ref={(node: HTMLButtonElement | null) => {
        self.current = node;
        menuActions?.setTrigger(node);
        assignRef(buttonRef, node);
      }}
      className={cx("ui-button", className)}
      aria-label={label}
      title={title}
      aria-labelledby={ariaLabelledBy}
      aria-disabled={ariaDisabled}
      aria-haspopup={ariaHasPopup}
      data-menu={dataMenu}
      data-tooltip-shortcut={tooltipShortcut || undefined}
      data-field-trigger={fieldTrigger ? "" : undefined}
      data-variant={variant}
      data-size={size}
      data-popup-open={isOpen ? "" : undefined}
      data-menu-join={joined ? "" : undefined}
      disabled={disabled}
      onKeyUp={(event) => {
        if (event.key !== " ") return;
        const active =
          event.currentTarget.ownerDocument.querySelector<HTMLElement>('[role^="menuitem"][data-highlighted]') ??
          event.currentTarget.ownerDocument.activeElement?.closest<HTMLElement>('[role^="menuitem"]');
        if (!active) return;
        event.preventDefault();
        event.stopPropagation();
        active.click();
      }}
      onPointerDown={(event) => {
        menuActions?.beginPointer(event);
        if (event.pointerType === "mouse" && event.button === 0) event.preventDefault();
      }}
      onMouseDown={(event: MouseEvent<HTMLButtonElement> & { preventBaseUIHandler?: () => void }) => {
        // WebKit dispatches a native mousedown after pointerdown. The press already opened or
        // closed the menu, so Base UI's own mousedown toggle must not act on it again: once React
        // has drawn the opened menu before this mousedown (a busy page, Leo's long chat on nightly
        // 3a63d6d), that toggle read it as open and closed it a frame later, and the click did
        // nothing. On a close, it would reopen it.
        if (event.button !== 0) return;
        if (menuActions?.takePress()) {
          event.preventDefault();
          event.preventBaseUIHandler?.();
        } else if (isOpen) event.preventDefault();
      }}
      onClick={(event) => {
        // A mouse click has already opened on press; keep it open after release. Keyboard clicks
        // retain Base UI's native toggle behavior.
        if (event.detail > 0) event.preventDefault();
      }}
    >
      {children}
    </BaseMenu.Trigger>
  );
}

export interface MenuPopupProps {
  /** The trigger marks a right-click point. Its menu can cross the point to show every row. */
  atPointer?: boolean;
  id?: string;
  label?: string;
  className?: string;
  /** Side of the trigger; submenus open at the inline end. */
  side?: "top" | "bottom" | "inline-end" | "inline-start";
  /** False keeps `side` while open (`useOpenSide` chose it); "shift" keeps it and slides the popup
   *  along it to stay in the window (openSide.ts `UiPopupFlip`); default flips when there is no room. */
  flip?: UiPopupFlip;
  align?: "start" | "center" | "end";
  /** What the menu is placed against (default: the menu button). */
  anchor?: ComponentProps<typeof BaseMenu.Positioner>["anchor"];
  /**
   * Where focus goes when the menu closes (default: its trigger). A page whose keys live in one
   * field (a picker's search) returns focus there.
   */
  finalFocus?: boolean | RefObject<HTMLElement | null>;
  /** Keys the menu takes beyond Base UI's own (a mode menu's number keys). */
  onKeyDown?: (event: KeyboardEvent<HTMLDivElement>) => void;
  /**
   * A selector for the box the menu (and its submenus) stays inside, found from the menu button
   * (the agent pane's chat column). Base UI sizes `--available-width` and `--available-height` to
   * it; without one, or when the button has no such ancestor, the box is the window.
   */
  boundary?: string;
  /**
   * False keeps the menu in the page when it has no room (default: it goes past the window's edge,
   * popupHost.ts). For a menu the native panel cannot draw: a rail beside its rows, a scroll area of
   * its own. It then fits by its own max height.
   */
  escapes?: boolean;
  /**
   * The menu starts at its trigger's leading edge and is at least as wide (Base UI's
   * `--anchor-width`): for a field-like trigger, a select or a host field, whose menu reads as its
   * drop-down (leo-workspace design/menus.md). The trigger says so with `data-field-trigger`.
   */
  matchTrigger?: boolean;
  /**
   * Aligns the currently checked radio item directly over the trigger (0 px X/Y text shift),
   * like Linear and macOS NSPopUpButton.
   */
  itemAligned?: boolean;
  /** False for a custom layout with its own scrolling columns. */
  scroll?: boolean;
  /** The popup rule this menu follows instead of the shared one (ui/popupSettle.ts): "results" for a
   * list that is the live answer to what is typed elsewhere, "own" for a popup that sizes itself. */
  popupSettle?: "results" | "own";
  /** Pinned below the scrolling rows, outside their edge fade. */
  footer?: ReactNode;
  /** Resizable from its edges away from its button, its size kept under `resize.id` (PopupResize.tsx).
   *  A top or bottom menu only; never a submenu. */
  resize?: PopupResizeOptions;
  children: ReactNode;
}

/// The surface class of the popup a submenu sits in, so the submenu wears the same surface (a themed
/// menu never gets a bare, see-through submenu).
const PopupSurface = createContext<string | undefined>(undefined);
/// Inside a menu's popup: a submenu's popup leaves its focus return to Base UI (its own item).
const InPopup = createContext(false);
/// The box a menu's popups stay inside (`MenuPopupProps.boundary`), so its submenus keep to it too.
const PopupBoundary = createContext<Element | undefined>(undefined);
/// The experiments' arms a menu's rows draw (menu-style-v2, menu-row-states), read once per menu.
type MenuArmsValue = { look: MenuStyleArm; states: MenuRowStatesArm };
const MenuArms = createContext<MenuArmsValue | null>(null);

export function MenuPopup({
  atPointer = false,
  id,
  label,
  className,
  side = "bottom",
  flip = true,
  align = "start",
  anchor,
  finalFocus,
  onKeyDown,
  boundary,
  escapes = true,
  matchTrigger = false,
  itemAligned = false,
  scroll = true,
  popupSettle,
  footer,
  resize,
  children,
}: MenuPopupProps) {
  const container = usePortalContainer();
  const positionMethod = useOverlayPosition();
  const padding = usePopupPadding();
  const host = usePopupHost();
  const menuState = use(MenuStateContext);
  const menuActions = use(MenuActionsContext);
  const nested = use(InPopup);
  // The boundary box, found from the menu button as the menu opens; a submenu inherits it.
  const inherited = use(PopupBoundary);
  const [own, setOwn] = useState<Element | undefined>(undefined);
  const menuOpen = menuState?.isOpen ?? false;
  useNativeFinalFocus(Boolean(menuState?.nativeAvailable && menuOpen), finalFocus);
  useLayoutEffect(() => {
    if (menuOpen) setOwn(boundary ? (menuActions?.getTrigger()?.closest(boundary) ?? undefined) : undefined);
  }, [boundary, menuActions, menuOpen]);
  const collisionBoundary = boundary ? own : inherited;
  // The experiments' arms (a Settings flip redraws live); a submenu draws its menu's.
  const parentArms = use(MenuArms);
  const look = useExperimentArm(menuStyleV2);
  const states = useExperimentArm(menuRowStates);
  const arms = useMemo<MenuArmsValue>(() => parentArms ?? { look, states }, [parentArms, look, states]);
  // menu-style-v2: a submenu's panel is flush with its row, its first row level with it.
  const flush = nested && side === "inline-end" && arms.look !== "off";
  const [popup, setPopup] = useState<HTMLElement | null>(null);
  // The popup's last node: Base UI asks where focus goes after the close fade, as it unmounts.
  const popupNode = useRef<HTMLElement | null>(null);
  const edges = useScrollEdges();
  const scrollerRef = useRef<HTMLDivElement | null>(null);
  const attachScroller = useCallback(
    (node: HTMLDivElement | null) => {
      scrollerRef.current = node;
      edges(node);
    },
    [edges],
  );
  const scrollLoop = useRef<number | null>(null);
  const scrollStopVis = useRef<(() => void) | null>(null);
  const growState = useRef<{
    mode: "none" | "grow-down" | "grow-up";
    initialHeight: number;
    currentHeight: number;
    maxHeight: number;
    reachedMax: boolean;
    adjusting: boolean;
  } | null>(null);
  const handleItemAlignedScroll = useCallback((scroller: HTMLDivElement): boolean => {
    const gs = growState.current;
    const node = popupNode.current;
    if (!gs || gs.reachedMax || gs.mode === "none" || gs.adjusting || !node || !node.isConnected) {
      return false;
    }
    const TOL = 1;
    const maxScroll = Math.max(0, scroller.scrollHeight - scroller.clientHeight);
    const scrollTop = scroller.scrollTop;
    const diff = gs.mode === "grow-down" ? maxScroll - scrollTop : scrollTop;
    if (diff <= 0) return false;

    const remaining = gs.maxHeight - gs.currentHeight;
    if (remaining <= TOL) {
      gs.reachedMax = true;
      return false;
    }

    const delta = Math.min(diff, remaining);
    const nextHeight = Math.ceil(gs.currentHeight + delta);
    if (nextHeight <= gs.currentHeight) return false;

    gs.adjusting = true;
    gs.currentHeight = nextHeight;
    node.style.setProperty("--item-align-h", `${nextHeight}px`);
    node.style.setProperty("--item-align-max-h", `${nextHeight}px`);
    if (gs.mode === "grow-up") {
      node.style.setProperty("--item-align-shift-y", `${-(nextHeight - gs.initialHeight)}px`);
    }

    const newMaxScroll = Math.max(0, scroller.scrollHeight - scroller.clientHeight);
    if (gs.mode === "grow-down") {
      const target = gs.maxHeight - nextHeight > TOL ? newMaxScroll : Math.min(newMaxScroll, scrollTop);
      if (Math.abs(scroller.scrollTop - target) > TOL) {
        scroller.scrollTop = target;
      }
    } else {
      const overshoot = Math.max(0, diff - delta);
      const target = Math.min(newMaxScroll, overshoot);
      if (Math.abs(scroller.scrollTop - target) > TOL) {
        scroller.scrollTop = target;
      }
    }

    if (gs.maxHeight - nextHeight <= TOL) {
      gs.reachedMax = true;
    }
    gs.adjusting = false;
    return true;
  }, []);
  const stopAutoScroll = useCallback(() => {
    if (scrollLoop.current !== null) {
      cancelAnimationFrame(scrollLoop.current);
      scrollLoop.current = null;
    }
    scrollStopVis.current?.();
    scrollStopVis.current = null;
  }, []);
  const startAutoScroll = useCallback(
    (direction: -1 | 1) => {
      stopAutoScroll();
      const doc = scrollerRef.current?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
      if (isPageHidden(doc)) return;
      if (doc && typeof doc.addEventListener === "function") {
        scrollStopVis.current = onPageVisibilityChange((hidden) => {
          if (hidden) stopAutoScroll();
        }, doc);
      }
      let last: number | null = null;
      let carry = 0;
      const step = (now: number) => {
        const box = scrollerRef.current;
        if (!box || !box.isConnected || isPageHidden(box.ownerDocument)) {
          stopAutoScroll();
          return;
        }
        const dt = last === null ? 16 : Math.min(48, Math.max(0, now - last));
        last = now;
        carry += direction * dt * 0.34;
        const px = Math.trunc(carry);
        if (px !== 0) {
          carry -= px;
          const before = box.scrollTop;
          box.scrollTop = before + px;
          const grew = handleItemAlignedScroll(box);
          if (!grew && box.scrollTop === before) {
            stopAutoScroll();
            return;
          }
        }
        scrollLoop.current = requestAnimationFrame(step);
      };
      scrollLoop.current = requestAnimationFrame(step);
    },
    [handleItemAlignedScroll, stopAutoScroll],
  );
  useLayoutEffect(() => {
    if (!menuOpen) stopAutoScroll();
    return stopAutoScroll;
  }, [menuOpen, stopAutoScroll]);
  // Settings item-aligned selects open directly over their trigger: immediately activate and focus
  // the checked option so its hover pill and aria/keyboard focus are live on frame 1.
  useLayoutEffect(() => {
    if (!itemAligned || !menuOpen) return;
    const node = popupNode.current;
    if (!node || !node.isConnected) return;
    node.removeAttribute("data-pointer-left");
    const doc = node.ownerDocument;
    if (isPageHidden(doc)) return;
    const checked = node.querySelector<HTMLElement>('[role="menuitemradio"][aria-checked="true"]');
    focusRoute(checked, "person", "item-aligned menu opens on its checked row", { preventScroll: true });
  }, [itemAligned, menuOpen]);
  useEffect(() => {
    if (!itemAligned || !menuOpen) return;
    const doc = popupNode.current?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
    let active = true;
    let frame: number | undefined;
    const cancelFrame = () => {
      if (frame !== undefined) {
        cancelAnimationFrame(frame);
        frame = undefined;
      }
    };
    const focusCheckedIfPopupFocused = () => {
      const node = popupNode.current;
      if (!node || !node.isConnected || isPageHidden(node.ownerDocument)) return;
      const focused = node.ownerDocument.activeElement;
      if (focused === node || !node.contains(focused)) {
        const checked = node.querySelector<HTMLElement>('[role="menuitemradio"][aria-checked="true"]');
        focusRoute(checked, "person", "item-aligned menu keeps focus on its checked row", { preventScroll: true });
      }
    };
    const schedule = () => {
      if (!active || isPageHidden(doc)) return;
      focusCheckedIfPopupFocused();
      if (frame === undefined) {
        frame = requestAnimationFrame(() => {
          frame = undefined;
          if (active) focusCheckedIfPopupFocused();
        });
      }
    };
    schedule();
    const stopVisibility =
      doc && typeof doc.addEventListener === "function"
        ? onPageVisibilityChange((hidden) => {
            if (hidden) {
              cancelFrame();
            } else {
              schedule();
            }
          }, doc)
        : () => {};
    return () => {
      active = false;
      cancelFrame();
      stopVisibility();
    };
  }, [itemAligned, menuOpen]);
  const keepPopup = useCallback(
    (node: HTMLElement | null) => {
      if (node) popupNode.current = node;
      if (host || atPointer) setPopup(node);
    },
    [host, atPointer],
  );
  // Opens at its final size and keeps it while data arrives (popupSettle.ts).
  const attachPopup = usePopupSettle<HTMLElement>(keepPopup);
  // Lock the checked radio item's text directly over the trigger's text (0 px X/Y shift)
  // via Floating UI's offset middleware. When clipped by the top or bottom viewport edge,
  // open anchored over the checked item and grow smoothly into the open viewport room as the
  // user scrolls toward the clipped edge (macOS NSPopUpButton / Base UI Select behavior).
  const alignedOffsets = useRef<{ sideOffset: number; alignOffset: number } | null>(null);
  useLayoutEffect(() => {
    if (!menuOpen) {
      alignedOffsets.current = null;
      growState.current = null;
    }
  }, [menuOpen]);
  const resolveItemAligned = (alignSide: "start" | "center" | "end") => {
    if (alignedOffsets.current) return alignedOffsets.current;
    const node = popupNode.current;
    const trigger = menuActions?.getTrigger();
    if (!node || !node.isConnected || !trigger) return null;
    const checked = node.querySelector<HTMLElement>('[role="menuitemradio"][aria-checked="true"]');
    if (!checked) return null;
    const scroller = resetItemAlignedNode(node, scrollerRef.current);

    const popRect = node.getBoundingClientRect();
    const trigRect = trigger.getBoundingClientRect();
    if (popRect.width === 0 || popRect.height === 0 || trigRect.height === 0) return null;
    const checkedRect = checked.getBoundingClientRect();
    const trigLabel = trigger.querySelector<HTMLElement>(".ui-select-value") ?? trigger;
    const trigLabelRect = trigLabel.getBoundingClientRect();
    const popStyle = globalThis.getComputedStyle?.(node);
    const checkedStyle = globalThis.getComputedStyle?.(checked);
    const rtl = checkedStyle?.direction === "rtl";
    const checkedPadStart = checkedStyle
      ? Number.parseFloat(rtl ? checkedStyle.paddingRight : checkedStyle.paddingLeft) || 0
      : 0;
    const padY =
      (popStyle ? Number.parseFloat(popStyle.paddingTop) || 0 : 0) +
      (popStyle ? Number.parseFloat(popStyle.paddingBottom) || 0 : 0);
    const borderY =
      (popStyle ? Number.parseFloat(popStyle.borderTopWidth) || 0 : 0) +
      (popStyle ? Number.parseFloat(popStyle.borderBottomWidth) || 0 : 0);
    const naturalH = scroller
      ? Math.max(popRect.height, scroller.scrollHeight + padY + borderY)
      : Math.max(popRect.height, node.scrollHeight);
    const checkedCenterYUnscrolled = checkedRect.top - popRect.top + checkedRect.height / 2;

    const EDGE = 12;
    const MIN_VISIBLE = 104;
    const vh = globalThis.innerHeight || 0;
    const maxViewportH = vh > 0 ? Math.max(MIN_VISIBLE, vh - EDGE * 2) : naturalH;
    const trigCenterY = trigRect.top + trigRect.height / 2;
    const idealTop = trigCenterY - checkedCenterYUnscrolled;
    const idealBottom = idealTop + naturalH;

    let top = idealTop;
    let availH = naturalH;
    let initialScroll = 0;
    let mode: "none" | "grow-down" | "grow-up" = "none";
    let maxGrowH = Math.min(naturalH, maxViewportH);

    if (vh > 0) {
      if (idealTop >= EDGE && idealBottom <= vh - EDGE) {
        // Fits completely with checked item aligned 0px over trigger.
        top = idealTop;
        availH = naturalH;
      } else if (idealTop < EDGE) {
        // Clipped at the top edge: pin top at EDGE, keep natural bottom (clamped to vh - EDGE),
        // align checked item over trigger via scrollTop, and grow downward as the user scrolls up.
        top = EDGE;
        const bottom = Math.min(idealBottom, vh - EDGE);
        availH = Math.max(Math.min(naturalH, MIN_VISIBLE), bottom - top);
        maxGrowH = Math.min(naturalH, vh - EDGE - top);
        const clippedTop = EDGE - idealTop;
        const maxScroll = Math.max(0, naturalH - availH);
        initialScroll = Math.max(0, Math.min(maxScroll, clippedTop));
        if (availH < maxGrowH - 1) mode = "grow-down";
      } else {
        // Clipped at the bottom edge: pin bottom at vh - EDGE, keep natural top,
        // and grow upward as the user scrolls down.
        const bottom = vh - EDGE;
        top = Math.max(EDGE, Math.min(idealTop, bottom - Math.min(naturalH, MIN_VISIBLE)));
        availH = Math.max(Math.min(naturalH, MIN_VISIBLE), bottom - top);
        maxGrowH = Math.min(naturalH, bottom - EDGE);
        const maxScroll = Math.max(0, naturalH - availH);
        initialScroll = Math.max(0, Math.min(maxScroll, checkedCenterYUnscrolled - (trigCenterY - top)));
        if (availH < maxGrowH - 1 && initialScroll <= 1) mode = "grow-up";
      }
    }

    const ceilAvailH = Math.ceil(availH);
    const ceilMaxGrowH = Math.ceil(maxGrowH);
    if (ceilAvailH < naturalH - 1) {
      node.style.setProperty("--item-align-h", `${ceilAvailH}px`);
      node.style.setProperty("--item-align-max-h", `${ceilAvailH}px`);
      setScrollerTop(scroller, Math.round(initialScroll));
    }
    growState.current = {
      mode,
      initialHeight: ceilAvailH,
      currentHeight: ceilAvailH,
      maxHeight: ceilMaxGrowH,
      reachedMax: mode === "none",
      adjusting: false,
    };

    const trigTextStartInTrigger = rtl ? trigRect.right - trigLabelRect.right : trigLabelRect.left - trigRect.left;
    const checkedTextStartInPopup =
      (rtl ? popRect.right - checkedRect.right : checkedRect.left - popRect.left) + checkedPadStart;

    const sideOffset = Math.round(top - trigRect.bottom);
    const alignOffset =
      alignSide === "end"
        ? Math.round(trigRect.width - popRect.width + checkedTextStartInPopup - trigTextStartInTrigger)
        : Math.round(trigTextStartInTrigger - checkedTextStartInPopup);
    alignedOffsets.current = { sideOffset, alignOffset };
    return alignedOffsets.current;
  };
  const itemAlignedSideOffset = (data: { align: "start" | "center" | "end" }) =>
    resolveItemAligned(data.align)?.sideOffset ?? UI_ANCHOR_GAP;
  const itemAlignedAlignOffset = (data: { align: "start" | "center" | "end" }) =>
    resolveItemAligned(data.align)?.alignOffset ?? 0;
  const pointPlace = usePointerMenuPosition(popup, atPointer ? (menuActions?.triggerRef ?? null) : null);
  // No room above or below in the page: past the window's edge (popupHost.ts). Side menus stay.
  useEscapingPopup(
    escapes && !itemAligned && (side === "top" || side === "bottom") ? host : null,
    popup,
    () => anchorElement(anchor, popup),
    {
      side: side === "top" ? "top" : "bottom",
      align: align === "end" ? "end" : "start",
      gap: UI_ANCHOR_GAP,
    },
  );
  if (menuState?.nativeAvailable) return null;
  if (menuState?.surfaceHidden) return null;
  return (
    <BaseMenu.Portal container={container}>
      <BaseMenu.Positioner
        className="ui-positioner"
        positionMethod={positionMethod}
        anchor={pointPlace?.anchor ?? anchor}
        side={pointPlace?.side ?? side}
        // A nested submenu stays on its inline axis: Base UI's default `fallbackAxisSide: "end"` drops a
        // narrow-pane submenu onto `bottom`/`top` right over its parent menu when neither side has full
        // width. `align: "flip"` keeps `flip` ahead of `shift` so wide panes still flip to `inline-start`,
        // while `sticky` enables cross-axis shift to clamp the submenu inside narrow panes without clipping.
        collisionAvoidance={
          itemAligned
            ? ({ side: "none", align: "shift", fallbackAxisSide: "none" } as const)
            : nested && flip === true
              ? ({ side: "flip", align: align === "center" ? "shift" : "flip", fallbackAxisSide: "none" } as const)
              : popupCollision(flip)
        }
        sticky={nested && flip === true ? true : undefined}
        collisionPadding={atPointer ? 0 : padding}
        {...(collisionBoundary ? { collisionBoundary } : {})}
        align={align}
        // Base UI types both offsets as `number | OffsetFunction` (internals/useAnchorPositioning.d.ts) and calls a
        // function on each placement, so a look's tokens are read when the submenu opens, not when it mounts.
        // Unset, a submenu keeps today's offsets: flush with its row under menu-style-v2, else the anchor gap.
        sideOffset={
          atPointer
            ? 0
            : itemAligned
              ? itemAlignedSideOffset
              : nested
                ? flush
                  ? flushSubmenuOffset
                  : submenuOffset
                : UI_ANCHOR_GAP
        }
        {...(itemAligned
          ? { alignOffset: itemAlignedAlignOffset }
          : nested && align !== "center"
            ? { alignOffset: flush ? flushSubmenuAlignOffset : submenuAlignOffset }
            : {})}
      >
        <BaseMenu.Popup
          data-pointer-menu={atPointer ? "" : undefined}
          data-item-aligned={itemAligned ? "" : undefined}
          // A shifted popup may use the window's height, not only the room on its side (popupSurface.css).
          data-popup-shift={flip === "shift" || itemAligned ? "" : undefined}
          data-popup-settle={popupSettle ?? (itemAligned ? "own" : undefined)}
          // A point menu measures its rows, as does a menu that can escape to the host.
          ref={attachPopup}
          id={id}
          aria-label={label}
          // The App's menu glass under the page (glass/hostGlass.ts).
          data-host-glass="menu"
          data-host-glass-cover=""
          data-surface-role="menu"
          // The experiments' arms (menuStyleV2, menuRowStates), styled in popupSurface.css; off draws none.
          data-menu-style={arms.look === "off" ? undefined : arms.look}
          data-menu-states={arms.states === "off" ? undefined : arms.states}
          className={cx(
            "ui-popup ui-glass ui-menu",
            scroll && "ui-popup-scroll-shell",
            matchTrigger && "ui-menu-match-trigger",
            className,
          )}
          finalFocus={
            finalFocus ??
            (nested ? undefined : (closeType) => focusAfterClose(closeType, menuActions, popupNode.current))
          }
          onPointerDown={() => {
            menuActions?.setKeyed(false);
          }}
          onPointerMove={(event) => {
            if (itemAligned) event.currentTarget.removeAttribute("data-pointer-left");
          }}
          onPointerLeave={(event) => {
            if (itemAligned) event.currentTarget.setAttribute("data-pointer-left", "");
          }}
          onKeyDown={(event) => {
            if (itemAligned) event.currentTarget.removeAttribute("data-pointer-left");
            menuActions?.setKeyed(true);
            // Escape puts the keyboard back on the menu button (escapeFocus.ts). Its own Escape
            // only, not a submenu's (React carries that one up through the portal).
            if (
              event.key === "Escape" &&
              !event.defaultPrevented &&
              !event.nativeEvent.isComposing &&
              event.keyCode !== 229 &&
              !event.metaKey &&
              !event.ctrlKey &&
              !event.altKey &&
              !event.shiftKey &&
              !nested &&
              finalFocus === undefined &&
              event.currentTarget.contains(event.target as Node)
            )
              focusAfterEscape(menuActions?.getTrigger());
            onKeyDown?.(event);
          }}
        >
          <InPopup value>
            <PopupBoundary value={collisionBoundary}>
              <MenuArms value={arms}>
                <PopupSurface value={className}>
                  {resize && !nested && (side === "top" || side === "bottom") && (
                    <PopupResizeGrips resize={resize} side={side} align={align === "end" ? "end" : "start"} />
                  )}
                  {scroll ? (
                    <div
                      ref={attachScroller}
                      className="ui-popup-scroll ui-scroll-edge-fade"
                      onScroll={itemAligned ? (event) => handleItemAlignedScroll(event.currentTarget) : undefined}
                    >
                      {children}
                    </div>
                  ) : (
                    children
                  )}
                  {itemAligned && scroll ? (
                    <>
                      <div
                        className="ui-menu-scroll-arrow"
                        data-dir="up"
                        aria-hidden="true"
                        onPointerEnter={() => startAutoScroll(-1)}
                        onPointerLeave={stopAutoScroll}
                        onPointerDown={(event) => {
                          event.preventDefault();
                          event.stopPropagation();
                          const box = scrollerRef.current;
                          if (!box) return;
                          box.scrollTop -= 90;
                          handleItemAlignedScroll(box);
                        }}
                        onWheel={(event) => {
                          const box = scrollerRef.current;
                          if (!box) return;
                          box.scrollTop += event.deltaY;
                          handleItemAlignedScroll(box);
                        }}
                      >
                        <svg
                          viewBox="0 0 16 16"
                          fill="none"
                          stroke="currentColor"
                          strokeWidth="1.7"
                          strokeLinecap="round"
                          strokeLinejoin="round"
                        >
                          <path d="m4.5 9.75 3.5-3.5 3.5 3.5" />
                        </svg>
                      </div>
                      <div
                        className="ui-menu-scroll-arrow"
                        data-dir="down"
                        aria-hidden="true"
                        onPointerEnter={() => startAutoScroll(1)}
                        onPointerLeave={stopAutoScroll}
                        onPointerDown={(event) => {
                          event.preventDefault();
                          event.stopPropagation();
                          const box = scrollerRef.current;
                          if (!box) return;
                          box.scrollTop += 90;
                          handleItemAlignedScroll(box);
                        }}
                        onWheel={(event) => {
                          const box = scrollerRef.current;
                          if (!box) return;
                          box.scrollTop += event.deltaY;
                          handleItemAlignedScroll(box);
                        }}
                      >
                        <svg
                          viewBox="0 0 16 16"
                          fill="none"
                          stroke="currentColor"
                          strokeWidth="1.7"
                          strokeLinecap="round"
                          strokeLinejoin="round"
                        >
                          <path d="m4.5 6.25 3.5 3.5 3.5-3.5" />
                        </svg>
                      </div>
                    </>
                  ) : null}
                  {footer}
                </PopupSurface>
              </MenuArms>
            </PopupBoundary>
          </InPopup>
        </BaseMenu.Popup>
      </BaseMenu.Positioner>
    </BaseMenu.Portal>
  );
}

/// Where focus goes when a top-level menu closes. A keyboard close puts it on the trigger, with its
/// ring. A pointer close (a pick or a press outside) puts focus back where it was when the menu
/// opened (the prompt), else on the trigger, never with a focus ring: a ring left on a chip after a
/// click away read as a stuck focus state (Leo 2026-10-18). Focus the close left elsewhere on purpose
/// (another chip's menu opened by the same press, a field clicked into) stays there.
function assignRef<T>(ref: RefObject<T | null> | undefined, value: T | null): void {
  if (ref) ref.current = value;
}

function resetItemAlignedNode(node: HTMLElement, scroller: HTMLElement | null): HTMLElement | null {
  node.style.removeProperty("--item-align-max-h");
  node.style.removeProperty("--item-align-h");
  node.style.removeProperty("--item-align-shift-y");
  const box = scroller ?? node.querySelector<HTMLElement>(".ui-popup-scroll");
  if (box) box.scrollTop = 0;
  return box;
}

function setScrollerTop(scroller: HTMLElement | null, top: number): void {
  if (!scroller) return;
  scroller.scrollTop = top;
  scroller.dispatchEvent(new Event("scroll"));
}

function focusAfterClose(
  closeType: string,
  menu: MenuActionsValue | null,
  popup: HTMLElement | null,
): boolean | HTMLElement | null {
  if (!menu) return true;
  const trigger = menu.getTrigger();
  const active = trigger?.ownerDocument.activeElement;
  if (active && active !== active.ownerDocument.body && !popup?.contains(active)) return false;
  if (closeType === "keyboard" || menu.isKeyed()) return trigger ?? true;
  const opener = menu.getOpener();
  const target =
    opener instanceof HTMLElement &&
    opener.isConnected &&
    opener !== opener.ownerDocument.body &&
    !opener.closest("[inert]")
      ? opener
      : trigger;
  if (target?.isConnected) focusWithRing(target, { preventScroll: true, focusVisible: false });
  return false;
}

/** A submenu's distance from its menu: a look's `--menu-submenu-offset` (px, on :root; negative
 *  overlaps the menu), else the gap every anchored menu takes. Read as the submenu is placed, so a
 *  look's stylesheet applies on the next open with no reload. */
function submenuOffset(): number {
  return rootLength("--menu-submenu-offset") ?? UI_ANCHOR_GAP;
}

/** A submenu's shift along its row: a look's `--menu-submenu-align-offset` (px; negative moves a
 *  submenu that grows down up, so its first row lines up with the row that opened it), else none. */
function submenuAlignOffset(): number {
  return rootLength("--menu-submenu-align-offset") ?? 0;
}

/** The same two under menu-style-v2, whose submenu sits flush with its row: unset, MENU_V2_INSET. */
function flushSubmenuOffset(): number {
  return rootLength("--menu-submenu-offset") ?? MENU_V2_INSET;
}

function flushSubmenuAlignOffset(): number {
  return rootLength("--menu-submenu-align-offset") ?? -MENU_V2_INSET;
}

function rootLength(token: string): number | undefined {
  const value = Number.parseFloat(getComputedStyle(document.documentElement).getPropertyValue(token));
  return Number.isFinite(value) ? value : undefined;
}

/** What a menu opened from: its `anchor` (an element or a virtual anchor), else its open trigger. */
function anchorElement(anchor: MenuPopupProps["anchor"], popup: HTMLElement | null): AnchorBox | null {
  const resolved = typeof anchor === "function" ? anchor() : anchor && "current" in anchor ? anchor.current : anchor;
  if (resolved && "getBoundingClientRect" in resolved) return resolved;
  if (resolved) return null;
  const triggers = popup?.ownerDocument.querySelectorAll("[aria-haspopup][data-popup-open]") ?? [];
  return triggers.length ? triggers[triggers.length - 1] : null;
}

export interface MenuItemProps {
  className?: string;
  /** Stable action id for automation and gallery fixtures. */
  "data-value"?: string;
  disabled?: boolean;
  /** Why a disabled row is disabled, one amber line under its label ("Needs sign-in"); drawn under
   *  the menu-row-states experiment.
   * @status experimental */
  reason?: string;
  /** The row's keyboard shortcut ("⌘C", "↩"), drawn with the one key hint (ui/KeyHint). */
  shortcut?: string | undefined;
  /** Text in the shortcut's column that is not a key (a count). */
  trailing?: ReactNode;
  /** A second, quieter line under the row's title (`children`, the title's text). */
  subtitle?: ReactNode;
  onPointerMove?(event: PointerEvent<HTMLElement>): void;
  onPointerEnter?(event: PointerEvent<HTMLElement>): void;
  onPointerLeave?(event: PointerEvent<HTMLElement>): void;
  onMouseEnter?(event: MouseEvent<HTMLElement>): void;
  onMouseLeave?(event: MouseEvent<HTMLElement>): void;
  /** The row took focus: the arrow keys focus the highlighted row. */
  onFocus?(event: FocusEvent<HTMLElement>): void;
  /** An `async` row returns its work's promise (the type stays `void`, so any handler fits). */
  onSelect?(event: MouseEvent<HTMLElement> | PointerEvent<HTMLElement>): void;
  /** The row's place among all of a windowed menu's rows (only some are mounted). */
  "aria-posinset"?: number;
  "aria-setsize"?: number;
  "aria-describedby"?: string;
  children: ReactNode;
}

/// A row's label, and under a disabled row its reason (menu-row-states). Off: the label alone.
function RowLabel({ disabled, reason, children }: { disabled?: boolean; reason?: string; children: ReactNode }) {
  const arms = use(MenuArms);
  if (!reason || !disabled || !arms || arms.states === "off") return children;
  return (
    <span className="ui-menu-text">
      {children}
      <span className="ui-menu-reason">{reason}</span>
    </span>
  );
}

export function MenuItem({
  className,
  "data-value": dataValue,
  disabled,
  reason,
  shortcut,
  trailing,
  subtitle,
  onPointerMove,
  onPointerEnter,
  onPointerLeave,
  onMouseEnter,
  onMouseLeave,
  onFocus,
  onSelect,
  closeOnClick,
  expanded,
  controls,
  "aria-posinset": posinset,
  "aria-setsize": setsize,
  "aria-describedby": ariaDescribedBy,
  destructive,
  async: isAsync,
  children,
}: MenuItemProps & {
  /** False keeps the menu open after a click (a row that shows or hides rows of its own menu). */
  closeOnClick?: boolean;
  /** A disclosure row: whether the rows it controls show. */
  expanded?: boolean;
  /** A disclosure row: the id of the rows it shows and hides. */
  controls?: string;
  /** Red, as a delete or close. */
  destructive?: boolean;
  /**
   * `onSelect` returns a promise (Open PR, Restart agent): under the menu-row-states experiment the
   * menu stays open at its size, the row spins in its trailing slot, and the menu closes when the
   * promise settles. Elsewhere the menu closes at once, as for any row.
   */
  async?: boolean;
}) {
  const context = use(MenuRowContext);
  const arms = use(MenuArms);
  const handledClick = useRef(false);
  const waits = Boolean(isAsync && arms && arms.states !== "off");
  const [pending, setPending] = useState(false);
  // The row is still drawn: a settle after the menu closed (Escape, a click away) does nothing.
  const mounted = useRef(true);
  useLayoutEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  const select = (event: MouseEvent<HTMLElement> | PointerEvent<HTMLElement>) => {
    if (!waits) {
      onSelect?.(event);
      return;
    }
    if (pending) return;
    const result: unknown = onSelect?.(event);
    if (!isThenable(result)) {
      context?.close();
      return;
    }
    setPending(true);
    const settle = () => {
      if (!mounted.current) return;
      setPending(false);
      context?.close();
    };
    result.then(settle, settle);
  };
  const keepsOpen = waits ? false : closeOnClick;
  return (
    <BaseMenu.Item
      className={cx("ui-menu-item", destructive && "ui-menu-item-destructive", className)}
      {...(dataValue === undefined ? {} : { "data-value": dataValue })}
      disabled={disabled}
      {...(keepsOpen === undefined ? {} : { closeOnClick: keepsOpen })}
      {...(expanded === undefined ? {} : { "aria-expanded": expanded })}
      {...(controls ? { "aria-controls": controls } : {})}
      {...(posinset === undefined ? {} : { "aria-posinset": posinset, "aria-setsize": setsize })}
      {...(ariaDescribedBy ? { "aria-describedby": ariaDescribedBy } : {})}
      {...(keepsOpen === false ? { "data-keeps-open": "" } : {})}
      {...(pending ? { "aria-busy": true, "data-pending": "" } : {})}
      onPointerMove={(event) => {
        context?.movePointer(event);
        onPointerMove?.(event);
      }}
      onPointerEnter={onPointerEnter}
      onPointerLeave={onPointerLeave}
      onMouseEnter={onMouseEnter}
      onMouseLeave={onMouseLeave}
      onFocus={onFocus}
      onPointerUp={(event) => {
        if (disabled) return;
        if (context?.activatePointer(event, () => select(event), keepsOpen === false)) {
          handledClick.current = true;
          event.preventDefault();
        }
        context?.endPointer();
      }}
      onClick={(event) => {
        if (handledClick.current) {
          handledClick.current = false;
          return;
        }
        select(event);
      }}
    >
      <RowLabel disabled={disabled} reason={reason}>
        {subtitle ? (
          <span className="ui-menu-text">
            <span className="ui-menu-label">{children}</span>
            <span className="ui-menu-subtitle">{subtitle}</span>
          </span>
        ) : (
          children
        )}
      </RowLabel>
      {shortcut || trailing != null ? (
        <span className="ui-menu-shortcut">{shortcut ? <KeyHint keys={shortcut} /> : trailing}</span>
      ) : null}
      {/* The async row's trailing slot, reserved from the start so its spinner moves nothing. */}
      {waits ? (
        <span className="ui-menu-async" aria-hidden="true">
          {pending ? <Spinner size={12} loading className="ui-menu-spinner" /> : null}
        </span>
      ) : null}
    </BaseMenu.Item>
  );
}

export interface MenuCheckboxItemProps extends Omit<MenuItemProps, "onSelect"> {
  checked: boolean;
  onCheckedChange(checked: boolean): void;
}

export function MenuCheckboxItem({
  className,
  disabled,
  reason,
  checked,
  onCheckedChange,
  children,
}: MenuCheckboxItemProps) {
  const context = use(MenuRowContext);
  const handledClick = useRef(false);
  return (
    <BaseMenu.CheckboxItem
      className={cx("ui-menu-item", className)}
      disabled={disabled}
      checked={checked}
      onCheckedChange={(next) => {
        if (handledClick.current) {
          handledClick.current = false;
          return;
        }
        onCheckedChange(next);
      }}
      onPointerMove={(event) => context?.movePointer(event)}
      onPointerUp={(event) => {
        if (disabled) return;
        if (context?.activatePointer(event, () => onCheckedChange(!checked))) {
          handledClick.current = true;
          event.preventDefault();
        }
        context?.endPointer();
      }}
    >
      <span className="ui-menu-check" aria-hidden="true">
        <BaseMenu.CheckboxItemIndicator>
          <MenuCheckGlyph />
        </BaseMenu.CheckboxItemIndicator>
      </span>
      <RowLabel disabled={disabled} reason={reason}>
        {children}
      </RowLabel>
    </BaseMenu.CheckboxItem>
  );
}

export interface MenuRadioGroupProps {
  value: string;
  onValueChange(value: string): void;
  children: ReactNode;
}

export function MenuRadioGroup({ value, onValueChange, children }: MenuRadioGroupProps) {
  return (
    <BaseMenu.RadioGroup value={value} onValueChange={(next) => onValueChange(String(next))}>
      {children}
    </BaseMenu.RadioGroup>
  );
}

export function MenuRadioItem({
  value,
  className,
  disabled,
  reason,
  shortcut,
  trailing,
  closeOnClick,
  label,
  title,
  "aria-posinset": posinset,
  "aria-setsize": setsize,
  children,
}: {
  value: string;
  /** Close the menu when picked (Base UI keeps a radio menu open by default). */
  closeOnClick?: boolean;
  /** The row's accessible name, for a row that draws only an icon. */
  label?: string;
  /** The row's tooltip. */
  title?: string;
} & Omit<MenuItemProps, "onSelect">) {
  const context = use(MenuRowContext);
  return (
    <BaseMenu.RadioItem
      className={cx("ui-menu-item", className)}
      value={value}
      aria-label={label}
      title={title}
      {...(posinset === undefined ? {} : { "aria-posinset": posinset, "aria-setsize": setsize })}
      disabled={disabled}
      closeOnClick={closeOnClick}
      onPointerMove={(event) => context?.movePointer(event)}
      onPointerUp={(event) => {
        if (disabled) return;
        if (context?.activatePointer(event, () => event.currentTarget.click())) event.preventDefault();
        context?.endPointer();
      }}
    >
      <span className="ui-menu-check" aria-hidden="true">
        <BaseMenu.RadioItemIndicator>
          <MenuCheckGlyph />
        </BaseMenu.RadioItemIndicator>
      </span>
      <RowLabel disabled={disabled} reason={reason}>
        {children}
      </RowLabel>
      {shortcut || trailing != null ? (
        <span className="ui-menu-shortcut">{shortcut ? <KeyHint keys={shortcut} /> : trailing}</span>
      ) : null}
    </BaseMenu.RadioItem>
  );
}

export function MenuGroup({ label, className, children }: { label: string; className?: string; children: ReactNode }) {
  return (
    <BaseMenu.Group className={cx("ui-menu-group", className)}>
      <BaseMenu.GroupLabel className="ui-menu-group-label">{label}</BaseMenu.GroupLabel>
      {children}
    </BaseMenu.Group>
  );
}

export function MenuSeparator() {
  return <BaseMenu.Separator className="ui-separator" />;
}

/** Keys a menu search field passes on to its menu: the arrows into the rows, Tab, Escape. */
const MENU_SEARCH_PASSES = new Set(["ArrowDown", "ArrowUp", "Tab", "Escape"]);

export interface MenuSearchFieldProps {
  value: string;
  onChange(value: string): void;
  /** The field's accessible name and placeholder. */
  label: string;
}

/** A search field at the top of a long menu: what it types narrows the rows below. The menu's
 * typeahead and Home/End never see its keys; the arrows move into the rows, Escape closes. */
export function MenuSearchField({ value, onChange, label }: MenuSearchFieldProps) {
  return (
    <input
      className="ui-field ui-menu-search"
      type="search"
      value={value}
      aria-label={label}
      placeholder={label}
      spellCheck={false}
      autoComplete="off"
      onChange={(event) => onChange(event.target.value)}
      onKeyDown={(event) => {
        if (event.nativeEvent.isComposing || event.keyCode === 229 || !MENU_SEARCH_PASSES.has(event.key))
          event.stopPropagation();
      }}
    />
  );
}

export interface SubmenuProps {
  label: ReactNode;
  className?: string;
  /** Extra classes on the nested popup, so it matches its parent menu's surface. */
  popupClassName?: string;
  disabled?: boolean;
  /** Vertical alignment of the nested popup; omitted keeps the room-aware default. */
  align?: "start" | "center" | "end";
  children: ReactNode;
}

/** A submenu: its item opens the nested popup at the inline end (right in LTR, left in RTL). Its popup
 * wears the parent popup's surface unless `popupClassName` names another.
 *
 * It grows the way its menu opened: up from the row's bottom in a menu that opened up (a composer's
 * menu at the window's foot), as Claude Code's and macOS's menus do (Leo 2026-10-21: "this effort
 * should open up top instead of bottom"), and down from the row's top in a menu that opened down. A
 * menu that opened sideways (a submenu's submenu) grows toward the room its row has. Base UI's
 * collision avoidance still flips or shifts it when that side has no room. */
export function Submenu({ label, className, popupClassName, disabled, align: requestedAlign, children }: SubmenuProps) {
  const surface = use(PopupSurface);
  const boundary = use(PopupBoundary);
  const trigger = useRef<HTMLDivElement | null>(null);
  const [align, setAlign] = useState<"start" | "center" | "end">(requestedAlign ?? "start");
  return (
    <BaseMenu.SubmenuRoot
      onOpenChange={(open) => {
        const row = trigger.current;
        if (open && row) setAlign(requestedAlign ?? (growsUp(row, boundary) ? "end" : "start"));
      }}
    >
      <BaseMenu.SubmenuTrigger
        ref={trigger}
        className={cx("ui-menu-item ui-submenu-trigger", className)}
        disabled={disabled}
      >
        {label}
        <span className="ui-submenu-chevron" aria-hidden="true" />
      </BaseMenu.SubmenuTrigger>
      <MenuPopup side="inline-end" align={align} className={popupClassName ?? surface}>
        {children}
      </MenuPopup>
    </BaseMenu.SubmenuRoot>
  );
}

/// Whether a submenu row's submenu grows up: when its menu opened up, never when it opened down
/// (a taller menu can put the row past the window's middle). Otherwise, whether the row has more
/// room above it than below it, inside the menu's box (the window when it has none).
function growsUp(row: Element, boundary: Element | undefined): boolean {
  const opened = row.closest(".ui-popup")?.getAttribute("data-side");
  if (opened === "top") return true;
  if (opened === "bottom") return false;
  const view = row.ownerDocument.defaultView;
  const box = boundary?.getBoundingClientRect() ?? { top: 0, bottom: view?.innerHeight ?? 0 };
  const rect = row.getBoundingClientRect();
  return rect.bottom - box.top > box.bottom - rect.top;
}
