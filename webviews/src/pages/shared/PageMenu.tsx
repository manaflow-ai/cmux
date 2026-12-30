// A point-anchored context menu for page surfaces. In the app it is the app's
// standard macOS menu (ui/nativeMenu.ts). Without a host, or when the host
// refuses, Base UI owns the menu semantics, keyboard navigation, dismissal and
// focus restoration; this adapter only supplies the pointer location and
// page-specific actions.
import { useEffect, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent } from "react";
import { Menu as BaseMenu } from "@base-ui/react/menu";
import { hasNativeMenuPick, nativeMenu, pickedId, type NativeMenuRow } from "../../ui/nativeMenu";
import { pointerAnchor, usePointerMenuPosition } from "../../ui/pointerMenuPosition";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../ui/Menu";
import type { NativePopupDescription, NativePopupEvent } from "../../ui/nativePopup";
import { popupAction } from "../../ui/popupDescriptors";
import { usePopupHost, usePortalContainer } from "../../ui/UiProvider";
import { useEscapingPopup } from "../../ui/popupHost";
import { usePopupSettle } from "../../ui/popupSettle";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export interface PageMenuItem {
  id: string;
  label: string;
  destructive?: boolean;
  separatorBefore?: boolean;
  disabled?: boolean;
  run: () => void;
}

export interface PageMenuProps {
  x: number;
  y: number;
  items: PageMenuItem[];
  onClose: () => void;
  /** The row or button that opened the menu, restored on Escape or dismissal. */
  returnFocus?: HTMLElement | null;
}

/** The keyboard's way to a row's menu: Shift-F10 or the context-menu key on a focused control
 * opens it at the control's bottom start corner, as `ContextMenu` does (ui/ContextMenu.tsx). Null
 * for any other key; a hit is handled (default prevented). */
export function pageMenuKey(event: KeyboardEvent): { x: number; y: number; returnFocus: HTMLElement } | null {
  if (
    event.defaultPrevented ||
    event.nativeEvent.isComposing ||
    event.keyCode === 229 ||
    event.metaKey ||
    event.ctrlKey ||
    event.altKey
  ) {
    return null;
  }
  if (!((event.key === "ContextMenu" && !event.shiftKey) || (event.key === "F10" && event.shiftKey))) return null;
  const target = event.target;
  if (!(target instanceof HTMLElement)) return null;
  if (isPageHidden(target.ownerDocument)) return null;
  event.preventDefault();
  const rect = target.getBoundingClientRect();
  const rtl = getComputedStyle(target).direction === "rtl";
  return { x: rtl ? rect.right : rect.left, y: rect.bottom, returnFocus: target };
}

export function PageMenu({ x, y, items, onClose, returnFocus }: PageMenuProps) {
  const onCloseRef = useRef(onClose);
  useLayoutEffect(() => {
    onCloseRef.current = onClose;
  }, [onClose]);
  useLayoutEffect(() => {
    returnFocus?.setAttribute("data-popup-open", "");
    return () => returnFocus?.removeAttribute("data-popup-open");
  }, [returnFocus]);
  const doc = returnFocus?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
  const hiddenNow = isPageHidden(doc);
  useEffect(() => {
    const targetDoc = returnFocus?.ownerDocument ?? document;
    const stop = onPageVisibilityChange((hidden) => {
      if (hidden) onCloseRef.current();
    }, targetDoc);
    if (isPageHidden(targetDoc)) onCloseRef.current();
    return stop;
  }, [returnFocus]);
  const popupHost = usePopupHost();
  // A host that refuses the native rows (an older app, a mock client) gets the actionable page menu.
  // Callers mount one PageMenu per opening, so the refusal lasts only for this menu.
  const [refused, setRefused] = useState(false);
  if (hiddenNow) return null;
  if (popupHost?.native && !refused) {
    return (
      <NativePageMenu
        x={x}
        y={y}
        items={items}
        onClose={onClose}
        onRefused={() => setRefused(true)}
        returnFocus={returnFocus}
      />
    );
  }
  return <LegacyPageMenu x={x} y={y} items={items} onClose={onClose} returnFocus={returnFocus} />;
}

/** The app path uses the same declarative native popup as every shared menu. */
function NativePageMenu({ x, y, items, onClose, onRefused, returnFocus }: PageMenuProps & { onRefused(): void }) {
  const finalFocus = useRef<HTMLElement | null>(returnFocus ?? null);
  const { model, itemsById } = useMemo(() => {
    const rows: NativePopupDescription["rows"] = [];
    const byId = new Map<string, PageMenuItem>();
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      if (!byId.has(item.id)) byId.set(item.id, item);
      if (item.separatorBefore) {
        rows.push({ id: `separator:${item.id}`, kind: "separator", label: "" });
      }
      rows.push({
        id: item.id,
        kind: "action",
        label: item.label,
        disabled: item.disabled,
      });
    }
    const nextModel: NativePopupDescription = {
      side: "bottom",
      align: "start",
      width: 220,
      rows,
    };
    return { model: nextModel, itemsById: byId };
  }, [items]);
  const native = useMemo(
    () => ({
      model,
      onEvent: (event: NativePopupEvent) => {
        if (event.type !== "pick" || !event.id) return;
        const action = popupAction(model, event.id);
        const item = itemsById.get(event.id);
        if (!action || !item || item.disabled) return;
        onClose();
        item.run();
      },
      onDismiss: onClose,
      onRefused,
    }),
    [itemsById, model, onClose, onRefused],
  );
  const anchorStyle = useMemo(() => ({ left: x, top: y }), [x, y]);
  return (
    <Menu
      open
      native={native}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <span className="page-menu-native-anchor" style={anchorStyle} aria-hidden="true">
        <MenuButton label="">
          <span aria-hidden="true" />
        </MenuButton>
      </span>
      <MenuPopup atPointer finalFocus={finalFocus}>
        {items.map((item) => (
          <span key={item.id}>
            {item.separatorBefore ? <MenuSeparator /> : null}
            <MenuItem
              className={item.destructive ? "ui-menu-item-destructive" : undefined}
              disabled={item.disabled}
              onSelect={item.run}
            >
              {item.label}
            </MenuItem>
          </span>
        ))}
      </MenuPopup>
    </Menu>
  );
}

/** Browser and legacy hosts retain the existing actionable fallback. */
function LegacyPageMenu({ x, y, items, onClose, returnFocus }: PageMenuProps) {
  const container = usePortalContainer();
  const opener = useRef<HTMLElement | null>(returnFocus ?? null);
  // A native menu can answer after its page/row has closed. Retired menus own no actions.
  const mounted = useRef(false);
  useLayoutEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  const anchor = useMemo(() => pointerAnchor(x, y), [x, y]);
  const host = usePopupHost();
  const [popup, setPopup] = useState<HTMLElement | null>(null);
  // Opens at its final size and keeps it while data arrives (popupSettle.ts).
  const settle = usePopupSettle<HTMLElement>(setPopup);
  const place = usePointerMenuPosition(popup, anchor);
  useEscapingPopup(host, popup, () => anchor, { side: "bottom", align: "start", gap: 0 });
  // The app's native menu, asked once per opening; a refusal (an older app) draws the page's.
  const [drawn, setDrawn] = useState(() => nativeMenu() === null);
  const asked = useRef(false);
  useEffect(() => {
    const doc = opener.current?.ownerDocument ?? document;
    if (isPageHidden(doc)) return;
    const native = nativeMenu();
    if (!native || asked.current) return;
    asked.current = true;
    const rows: NativeMenuRow[] = [];
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      if (item.separatorBefore) rows.push({ id: `separator:${item.id}`, label: "", separator: true });
      rows.push({ id: item.id, label: item.label, ...(item.disabled ? { disabled: true } : {}) });
    }
    native({ items: rows, point: { x, y } }).then(
      (reply) => {
        if (!mounted.current) return;
        // Older hosts can answer an unknown operation with a successful empty acknowledgement.
        // That means the menu never opened; let Base UI draw an actionable one instead.
        if (!hasNativeMenuPick(reply)) {
          if (!isPageHidden(doc)) setDrawn(true);
          return;
        }
        const chosen = items.find((item) => item.id === pickedId(reply) && !item.disabled);
        onClose();
        if (chosen) chosen.run();
        else if (opener.current?.isConnected && !isPageHidden(opener.current.ownerDocument)) {
          opener.current.focus({ preventScroll: true });
        }
      },
      () => {
        if (mounted.current && !isPageHidden(doc)) setDrawn(true);
      },
    );
  }, [items, x, y, onClose]);
  if (!drawn) return null;

  return (
    <BaseMenu.Root
      open
      modal
      loopFocus
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <BaseMenu.Portal container={container}>
        <BaseMenu.Positioner
          className="page-menu-positioner"
          anchor={place?.anchor ?? anchor}
          collisionPadding={0}
          positionMethod="fixed"
          side={place?.side ?? "bottom"}
          align="start"
          sideOffset={0}
        >
          <BaseMenu.Popup
            ref={settle}
            data-pointer-menu=""
            className="page-menu ui-popup ui-glass"
            finalFocus={() => opener.current}
          >
            {items.map((item) => (
              <PageMenuRow key={item.id} item={item} onClose={onClose} />
            ))}
          </BaseMenu.Popup>
        </BaseMenu.Positioner>
      </BaseMenu.Portal>
    </BaseMenu.Root>
  );
}

function PageMenuRow({ item, onClose }: { item: PageMenuItem; onClose: () => void }) {
  const run = () => {
    if (item.disabled) return;
    onClose();
    item.run();
  };

  return (
    <div role="none">
      {item.separatorBefore ? <hr className="page-menu-separator" /> : null}
      <BaseMenu.Item
        className={(state) =>
          `page-menu-item${state.highlighted ? " active" : ""}${item.destructive ? " destructive" : ""}`
        }
        disabled={item.disabled}
        onClick={run}
      >
        {item.label}
      </BaseMenu.Item>
    </div>
  );
}
