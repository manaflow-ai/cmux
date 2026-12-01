// Menus over Base UI Menu: button, items, check/radio items, groups, separators, submenus.
// Base UI owns roles, focus, direction-aware arrows, typeahead and Escape per level.
import { PopupResizeGrips, type PopupResizeOptions } from "./PopupResize";
import {
  createContext,
  use,
  useCallback,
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
  /** Optional declarative rows for WebPopupHost; when set, no popup rows mount in the page. */
  native?: {
    model: NativePopupDescription;
    onEvent?(event: NativePopupEvent): void;
    onDismiss?(): void;
    /** The host refused to draw the rows; the menu stays open for the owner's fallback. */
    onRefused?(): void;
  };
  onOpenChange?(open: boolean): void;
  onOpenChangeComplete?(open: boolean): void;
  children: ReactNode;
}

const POINTER_SLOP = 4;
type PointerSession = { pointerId: number; x: number; y: number; moved: boolean; handled: boolean };
/** What a row asks of its menu: one object for the menu's life (MenuRowContext), so a menu redraw
 * redraws only rows whose own props changed. */
interface MenuRowActions {
  movePointer(event: PointerEvent<HTMLElement>): void;
  /** `keepOpen`: the row shows or hides rows of its own menu (`closeOnClick={false}`). */
  activatePointer(event: PointerEvent<HTMLElement>, activate: () => void, keepOpen?: boolean): boolean;
  endPointer(): void;
  /** Closes the menu (an async row settled, menu-row-states). */
  close(): void;
}
interface MenuContextValue {
  isOpen: boolean;
  /** Its page is hidden under another: the popup is not drawn (surfaceHidden.ts). */
  surfaceHidden: boolean;
  nativeAvailable: boolean;
  /** The menu button, where Escape returns the keyboard. */
  trigger: RefObject<HTMLButtonElement | null>;
  /** Focus when the menu opened; a pointer close restores it. */
  opener: RefObject<Element | null>;
  /** The last input in the open menu was a key (Base UI's close type names how it opened). */
  keyed: RefObject<boolean>;
  beginPointer(event: PointerEvent<HTMLElement>): void;
  /** Whether a mouse press already toggled the menu on pointerdown (once per press). */
  takePress(): boolean;
}
const MenuContext = createContext<MenuContextValue | null>(null);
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
  // Set by a mouse press that toggled the menu on pointerdown; its mousedown takes it (MenuButton).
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
  // The rows' actions close through this render's setMenuOpen, read when a row is picked.
  const closeMenu = useRef(() => {});
  useLayoutEffect(() => {
    closeMenu.current = () => setMenuOpen(false);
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
      if (!keepOpen) closeMenu.current();
      return true;
    },
    endPointer() {
      // Pointerup is handled by the press session's document listener (pressRelease.ts) so the row
      // remains selectable while the original trigger still owns pointer capture.
    },
    close() {
      closeMenu.current();
    },
  }));
  const context: MenuContextValue = {
    isOpen,
    surfaceHidden,
    nativeAvailable,
    trigger,
    opener,
    keyed,
    beginPointer(event) {
      pressed.current = false;
      if (!isMousePress(event)) return;
      pressed.current = true;
      const wasOpen = isOpen;
      pointerCleanup.current?.();
      pointerCleanup.current = null;
      session.current = null;
      // A mouse press on an open trigger is a toggle; otherwise Base UI's click would see the outside
      // press close the menu and reopen it.
      if (wasOpen) {
        setMenuOpen(false);
        return;
      }
      session.current = {
        pointerId: event.pointerId,
        x: event.clientX,
        y: event.clientY,
        moved: false,
        handled: false,
      };
      setMenuOpen(true);
      // The App draws this menu natively: its panel follows the held press and picks the row under the
      // release (NativePopupHost press-release). The page sees only that release; a page row under the
      // panel must not run and the menu must not close on it.
      if (nativeAvailable) {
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
        // A row that keeps its menu open (`closeOnClick={false}`) keeps it open here too.
        picked: (row) => {
          if (!row.hasAttribute("data-keeps-open")) setMenuOpen(false);
        },
        close: () => setMenuOpen(false),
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
  };
  // A menu opened via `open` (automation, parent state) skips setMenuOpen: record current focus
  // unless the popup took it, so a close never returns to a past session's opener.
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
    <MenuContext value={context}>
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
    </MenuContext>
  );
}

export interface MenuButtonProps {
  className?: string;
  /** Accessible name when the button shows only an icon. */
  label?: string;
  /** Hover tooltip (shown by the page's title tooltips). */
  title?: string;
  disabled?: boolean;
  "aria-disabled"?: boolean;
  "aria-haspopup"?: "menu" | "listbox" | "dialog";
  "aria-labelledby"?: string;
  /** The name automation finds the menu by (`button[data-menu]`), whatever the UI language. */
  "data-menu"?: string;
  /** Keycaps of the shortcut that opens it, drawn after the tooltip (ui/titleTooltips.ts). */
  "data-tooltip-shortcut"?: string | undefined;
  /** Also holds the button, for callers anchoring other UI to it. */
  buttonRef?: RefObject<HTMLButtonElement | null>;
  /** A field-like trigger (select, host field): its menu opens as wide as it (`matchTrigger`). */
  fieldTrigger?: boolean;
  /** With the `ui-btn` class: a `Button`'s variant and size, for its hover, press and open fills
   *  (controls.css). */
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
  const context = use(MenuContext);
  const self = useRef<HTMLButtonElement | null>(null);
  const isOpen = !!context?.isOpen;
  // While open, its row keeps its actions shown (ui/popupWithin.ts) from the frame
  // `data-popup-open` lands; cleared on close and unmount.
  useLayoutEffect(() => (isOpen ? markPopupWithin(self.current) : undefined), [isOpen]);
  // menu-row-states "on": the open trigger takes the panel's fill (popupSurface.css).
  const joined = useExperimentArm(menuRowStates) === "on";
  return (
    <BaseMenu.Trigger
      ref={(node: HTMLButtonElement | null) => {
        self.current = node;
        if (context) context.trigger.current = node;
        if (buttonRef) buttonRef.current = node;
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
      data-popup-open={context?.isOpen ? "" : undefined}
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
        context?.beginPointer(event);
        if (event.pointerType === "mouse" && event.button === 0) event.preventDefault();
      }}
      onMouseDown={(event: MouseEvent<HTMLButtonElement> & { preventBaseUIHandler?: () => void }) => {
        // WebKit sends a native mousedown after pointerdown. The press already toggled the menu, so Base
        // UI's mousedown toggle must not act again: once React had drawn the opened menu before this
        // mousedown (busy page, Leo's long chat on nightly 3a63d6d), it read open and closed it a frame
        // later. On a close, it would reopen.
        if (event.button !== 0) return;
        if (context?.takePress()) {
          event.preventDefault();
          event.preventBaseUIHandler?.();
        } else if (context?.isOpen) event.preventDefault();
      }}
      onClick={(event) => {
        // A mouse click already opened on press; keep it open after release. Keyboard clicks keep Base
        // UI's toggle.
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
  /** False keeps `side` while open (`useOpenSide` chose it); "shift" keeps it and slides along it to
   *  stay in the window (openSide.ts `UiPopupFlip`); default flips when there is no room. */
  flip?: UiPopupFlip;
  align?: "start" | "center" | "end";
  /** What the menu is placed against (default: the menu button). */
  anchor?: ComponentProps<typeof BaseMenu.Positioner>["anchor"];
  /** Where focus goes on close (default: the trigger); a page whose keys live in one field returns it there. */
  finalFocus?: boolean | RefObject<HTMLElement | null>;
  /** Keys the menu takes beyond Base UI's (a mode menu's number keys). */
  onKeyDown?: (event: KeyboardEvent<HTMLDivElement>) => void;
  /** Selector for the box the menu and submenus stay inside, found from the menu button (the agent
   * pane's chat column). Base UI sizes `--available-width`/`--available-height` to it; with none, the
   * box is the window. */
  boundary?: string;
  /** False keeps the menu in the page when it has no room (default: it goes past the window's edge,
   * popupHost.ts). For menus the native panel cannot draw (a rail beside rows, own scroll area); it
   * fits by its own max height. */
  escapes?: boolean;
  /** The menu starts at the trigger's leading edge and is at least as wide (`--anchor-width`), so a
   * select or host field reads as a drop-down (leo-workspace design/menus.md). The trigger sets
   * `data-field-trigger`. */
  matchTrigger?: boolean;
  /** False for a custom layout with its own scrolling columns. */
  scroll?: boolean;
  /** Popup rule instead of the shared one (ui/popupSettle.ts): "results" for a list answering what is
   * typed elsewhere, "own" for a popup that sizes itself. */
  popupSettle?: "results" | "own";
  /** Pinned below the scrolling rows, outside their edge fade. */
  footer?: ReactNode;
  /** Resizable from edges away from its button, size kept under `resize.id` (PopupResize.tsx).
   *  Top or bottom menu only; never a submenu. */
  resize?: PopupResizeOptions;
  children: ReactNode;
}

/// Surface class of the popup a submenu sits in, so a themed menu never gets a bare submenu.
const PopupSurface = createContext<string | undefined>(undefined);
/// Inside a menu's popup: a submenu's popup leaves focus return to Base UI.
const InPopup = createContext(false);
/// The box a menu's popups stay inside (`MenuPopupProps.boundary`); submenus keep to it too.
const PopupBoundary = createContext<Element | undefined>(undefined);
/// Experiment arms a menu's rows draw (menu-style-v2, menu-row-states), read once per menu.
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
  const menu = use(MenuContext);
  const nested = use(InPopup);
  // Boundary box, found from the menu button on open; a submenu inherits it.
  const inherited = use(PopupBoundary);
  const [own, setOwn] = useState<Element | undefined>(undefined);
  const triggerRef = menu?.trigger;
  const menuOpen = menu?.isOpen ?? false;
  useNativeFinalFocus(Boolean(menu?.nativeAvailable && menuOpen), finalFocus);
  useLayoutEffect(() => {
    if (menuOpen) setOwn(boundary ? (triggerRef?.current?.closest(boundary) ?? undefined) : undefined);
  }, [boundary, triggerRef, menuOpen]);
  const collisionBoundary = boundary ? own : inherited;
  // Experiment arms (a Settings flip redraws live); a submenu draws its menu's.
  const parentArms = use(MenuArms);
  const look = useExperimentArm(menuStyleV2);
  const states = useExperimentArm(menuRowStates);
  const arms = useMemo<MenuArmsValue>(() => parentArms ?? { look, states }, [parentArms, look, states]);
  // menu-style-v2: a submenu's panel is flush with its row, first row level with it.
  const flush = nested && side === "inline-end" && arms.look !== "off";
  const [popup, setPopup] = useState<HTMLElement | null>(null);
  // Last popup node: Base UI asks where focus goes after the close fade, as it unmounts.
  const popupNode = useRef<HTMLElement | null>(null);
  const edges = useScrollEdges();
  const keepPopup = useCallback(
    (node: HTMLElement | null) => {
      if (node) popupNode.current = node;
      if (host || atPointer) setPopup(node);
    },
    [host, atPointer],
  );
  // Opens at final size and keeps it while data arrives (popupSettle.ts).
  const attachPopup = usePopupSettle<HTMLElement>(keepPopup);
  const pointPlace = usePointerMenuPosition(popup, atPointer ? (triggerRef ?? null) : null);
  // No room above or below in the page: past the window's edge (popupHost.ts). Side menus stay.
  useEscapingPopup(
    escapes && (side === "top" || side === "bottom") ? host : null,
    popup,
    () => anchorElement(anchor, popup),
    {
      side: side === "top" ? "top" : "bottom",
      align: align === "end" ? "end" : "start",
      gap: UI_ANCHOR_GAP,
    },
  );
  if (menu?.nativeAvailable) return null;
  if (menu?.surfaceHidden) return null;
  return (
    <BaseMenu.Portal container={container}>
      <BaseMenu.Positioner
        className="ui-positioner"
        positionMethod={positionMethod}
        anchor={pointPlace?.anchor ?? anchor}
        side={pointPlace?.side ?? side}
        collisionAvoidance={popupCollision(flip)}
        collisionPadding={atPointer ? 0 : padding}
        {...(collisionBoundary ? { collisionBoundary } : {})}
        align={align}
        // Base UI accepts `number | OffsetFunction` (internals/useAnchorPositioning.d.ts) and calls the
        // function per placement, so a look's tokens are read on open. Unset: flush under menu-style-v2,
        // else the anchor gap.
        sideOffset={atPointer ? 0 : nested ? (flush ? flushSubmenuOffset : submenuOffset) : UI_ANCHOR_GAP}
        {...(nested ? { alignOffset: flush ? flushSubmenuAlignOffset : submenuAlignOffset } : {})}
      >
        <BaseMenu.Popup
          data-pointer-menu={atPointer ? "" : undefined}
          // A shifted popup may use the window's height, not just its side's room (popupSurface.css).
          data-popup-shift={flip === "shift" ? "" : undefined}
          data-popup-settle={popupSettle}
          // A point menu measures its rows, as does a menu that can escape to the host.
          ref={attachPopup}
          id={id}
          aria-label={label}
          // The App's menu glass under the page (glass/hostGlass.ts).
          data-host-glass="menu"
          data-host-glass-cover=""
          data-surface-role="menu"
          // Experiment arms (menuStyleV2, menuRowStates), styled in popupSurface.css; off draws none.
          data-menu-style={arms.look === "off" ? undefined : arms.look}
          data-menu-states={arms.states === "off" ? undefined : arms.states}
          className={cx(
            "ui-popup ui-glass ui-menu",
            scroll && "ui-popup-scroll-shell",
            matchTrigger && "ui-menu-match-trigger",
            className,
          )}
          finalFocus={
            finalFocus ?? (nested ? undefined : (closeType) => focusAfterClose(closeType, menu, popupNode.current))
          }
          onPointerDown={() => {
            if (menu) menu.keyed.current = false;
          }}
          onKeyDown={(event) => {
            if (menu) menu.keyed.current = true;
            // Escape returns the keyboard to the menu button (escapeFocus.ts), for its own Escape only; a
            // submenu's bubbles up through the portal.
            if (
              event.key === "Escape" &&
              !nested &&
              finalFocus === undefined &&
              event.currentTarget.contains(event.target as Node)
            )
              focusAfterEscape(menu?.trigger.current);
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
                    <div ref={edges} className="ui-popup-scroll ui-scroll-edge-fade">
                      {children}
                    </div>
                  ) : (
                    children
                  )}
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

/// Where focus goes when a top-level menu closes. Keyboard close: the trigger, with ring. Pointer
/// close (pick or outside press): where focus was at open, else the trigger, never with a ring: a
/// ring left on a chip read as stuck focus (Leo 2026-10-18). Focus the close left elsewhere on
/// purpose (another chip's menu, a clicked field) stays.
function focusAfterClose(
  closeType: string,
  menu: MenuContextValue | null,
  popup: HTMLElement | null,
): boolean | HTMLElement | null {
  if (!menu) return true;
  const active = menu.trigger.current?.ownerDocument.activeElement;
  if (active && active !== active.ownerDocument.body && !popup?.contains(active)) return false;
  if (closeType === "keyboard" || menu.keyed.current) return menu.trigger.current ?? true;
  const opener = menu.opener.current;
  const target =
    opener instanceof HTMLElement &&
    opener.isConnected &&
    opener !== opener.ownerDocument.body &&
    !opener.closest("[inert]")
      ? opener
      : menu.trigger.current;
  if (target?.isConnected) focusWithRing(target, { preventScroll: true, focusVisible: false });
  return false;
}

/** A submenu's distance from its menu: a look's `--menu-submenu-offset` (px on :root; negative
 *  overlaps), else the anchor gap. Read at placement, so a new look applies on next open. */
function submenuOffset(): number {
  return rootLength("--menu-submenu-offset") ?? UI_ANCHOR_GAP;
}

/** A submenu's shift along its row: `--menu-submenu-align-offset` (px; negative moves a
 *  down-growing submenu up to line its first row with the opener), else 0. */
function submenuAlignOffset(): number {
  return rootLength("--menu-submenu-align-offset") ?? 0;
}

/** The same under menu-style-v2 (flush submenu): unset, MENU_V2_INSET. */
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

/** What a menu opened from: its `anchor` (element or virtual), else its open trigger. */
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
   *  menu-row-states.
   * @status experimental */
  reason?: string;
  /** The row's shortcut ("⌘C", "↩"), drawn with ui/KeyHint. */
  shortcut?: string | undefined;
  /** Non-key text in the shortcut column (a count). */
  trailing?: ReactNode;
  /** A quieter second line under the title (`children`). */
  subtitle?: ReactNode;
  onPointerMove?(event: PointerEvent<HTMLElement>): void;
  onPointerEnter?(event: PointerEvent<HTMLElement>): void;
  onPointerLeave?(event: PointerEvent<HTMLElement>): void;
  onMouseEnter?(event: MouseEvent<HTMLElement>): void;
  onMouseLeave?(event: MouseEvent<HTMLElement>): void;
  /** The row took focus: arrow keys focus the highlighted row. */
  onFocus?(event: FocusEvent<HTMLElement>): void;
  /** An `async` row returns its work's promise (type stays `void`, so any handler fits). */
  onSelect?(event: MouseEvent<HTMLElement> | PointerEvent<HTMLElement>): void;
  /** The row's place among all rows of a windowed menu (only some mounted). */
  "aria-posinset"?: number;
  "aria-setsize"?: number;
  children: ReactNode;
}

/// A row's label, plus the reason under a disabled row (menu-row-states). Off: label only.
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
  destructive,
  async: isAsync,
  children,
}: MenuItemProps & {
  /** False keeps the menu open after a click (a row that shows or hides rows of its own menu). */
  closeOnClick?: boolean;
  /** A disclosure row: whether the rows it controls show. */
  expanded?: boolean;
  /** A disclosure row: id of the rows it shows and hides. */
  controls?: string;
  /** Red, as a delete or close. */
  destructive?: boolean;
  /**
   * `onSelect` returns a promise (Open PR, Restart agent): under menu-row-states the menu stays open at
   * its size, the row spins in its trailing slot, and the menu closes on settle. Elsewhere it closes
   * at once.
   */
  async?: boolean;
}) {
  const context = use(MenuRowContext);
  const arms = use(MenuArms);
  const handledClick = useRef(false);
  const waits = Boolean(isAsync && arms && arms.states !== "off");
  const [pending, setPending] = useState(false);
  // A settle after the menu closed (Escape, click away) does nothing.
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
  /** Close when picked (Base UI keeps a radio menu open by default). */
  closeOnClick?: boolean;
  /** Accessible name for an icon-only row. */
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

/** Keys a menu search field passes to its menu: arrows into the rows, Tab, Escape. */
const MENU_SEARCH_PASSES = new Set(["ArrowDown", "ArrowUp", "Tab", "Escape"]);

export interface MenuSearchFieldProps {
  value: string;
  onChange(value: string): void;
  /** The field's accessible name and placeholder. */
  label: string;
}

/** A search field atop a long menu narrowing the rows below. Menu typeahead and Home/End never see
 * its keys; arrows move into the rows, Escape closes. */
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
        if (!MENU_SEARCH_PASSES.has(event.key)) event.stopPropagation();
      }}
    />
  );
}

export interface SubmenuProps {
  label: ReactNode;
  className?: string;
  /** Extra classes on the nested popup, to match its parent's surface. */
  popupClassName?: string;
  disabled?: boolean;
  /** Vertical alignment of the nested popup; omitted keeps the room-aware default. */
  align?: "start" | "end";
  children: ReactNode;
}

/** A submenu: its item opens the nested popup at the inline end. The popup wears the parent's
 * surface unless `popupClassName` names another.
 *
 * It grows the way its menu opened: up from the row's bottom in a menu that opened up, as Claude
 * Code's and macOS's do (Leo 2026-10-21: "this effort
 * should open up top instead of bottom"); down from the row's top otherwise; sideways menus grow
 * toward the room the row has. Base UI collision avoidance still flips or shifts it. */
export function Submenu({ label, className, popupClassName, disabled, align: requestedAlign, children }: SubmenuProps) {
  const surface = use(PopupSurface);
  const boundary = use(PopupBoundary);
  const trigger = useRef<HTMLDivElement | null>(null);
  const [align, setAlign] = useState<"start" | "end">(requestedAlign ?? "start");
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

/// Whether a submenu grows up: always when its menu opened up, never when it opened down (a taller
/// menu can put the row past the window's middle); else when the row has more room above than
/// below, inside the menu's box (window if none).
function growsUp(row: Element, boundary: Element | undefined): boolean {
  const opened = row.closest(".ui-popup")?.getAttribute("data-side");
  if (opened === "top") return true;
  if (opened === "bottom") return false;
  const view = row.ownerDocument.defaultView;
  const box = boundary?.getBoundingClientRect() ?? { top: 0, bottom: view?.innerHeight ?? 0 };
  const rect = row.getBoundingClientRect();
  return rect.bottom - box.top > box.bottom - rect.top;
}
