import { useEffect, useRef, useState, type ReactNode } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator, Submenu } from "../../ui/Menu";
import type { NativePopupDescription, NativePopupEvent, NativePopupRow } from "../../ui/nativePopup";
import type { SceneDispatch } from "./SceneRenderer";
import { SceneSymbol } from "./SceneSymbol";
import { sceneRecord, sceneText } from "./sceneStyle";

type Entry = {
  path: number[];
  title: string;
  symbol?: string;
  disabled: boolean;
  destructive: boolean;
  divider: boolean;
  children?: Entry[];
};

function entries(value: unknown, path: number[] = [], depth = 0): Entry[] {
  if (!Array.isArray(value) || depth > 64) return [];
  const out: Entry[] = [];
  for (let index = 0; index < value.length; index += 1) {
    const item = sceneRecord(value[index]);
    const next = [...path, index];
    const entry: Entry = {
      path: next,
      title: sceneText(item.title),
      symbol: typeof item.symbol === "string" ? item.symbol : undefined,
      disabled: item.disabled === true,
      destructive: item.destructive === true,
      divider: item.divider === true,
    };
    if (Array.isArray(item.children)) entry.children = entries(item.children, next, depth + 1);
    out.push(entry);
  }
  return out;
}

function rows(items: Entry[]): NativePopupRow[] {
  const out: NativePopupRow[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const row: NativePopupRow = {
      id: item.path.join("."),
      kind: item.divider ? "separator" : item.children ? "submenu" : "action",
      label: item.title,
      icon: item.symbol,
      disabled: item.disabled,
    };
    if (item.children) row.children = rows(item.children);
    out.push(row);
  }
  return out;
}

function MenuRows({ items, pick }: { items: Entry[]; pick: (path: number[]) => void }) {
  return items.map((item) => {
    const key = item.path.join(".");
    if (item.divider) return <MenuSeparator key={key} />;
    const label = (
      <>
        {item.symbol ? <SceneSymbol symbol={item.symbol} className="ui-menu-icon" /> : null}
        <span>{item.title}</span>
      </>
    );
    if (item.children)
      return (
        <Submenu key={key} label={label} disabled={item.disabled}>
          <MenuRows items={item.children} pick={pick} />
        </Submenu>
      );
    return (
      <MenuItem
        key={key}
        disabled={item.disabled}
        className={item.destructive ? "cmux-app-scene-menu-danger" : undefined}
        onSelect={() => pick(item.path)}
      >
        {label}
      </MenuItem>
    );
  });
}

function useSceneMenu(value: unknown, node: string, dispatch: SceneDispatch) {
  const items = entries(value);
  const pick = (path: number[]) => dispatch(node, "menu", { path });
  const native: { model: NativePopupDescription; onEvent: (event: NativePopupEvent) => void } = {
    model: { side: "bottom", align: "start", width: 220, rows: rows(items) },
    onEvent(event) {
      if (event.type !== "pick" || !event.id) return;
      let level = items;
      let found: Entry | undefined;
      let start = 0;
      const id = event.id;
      const len = id.length;
      while (start <= len) {
        const dot = id.indexOf(".", start);
        const end = dot === -1 ? len : dot;
        const index = Number(id.slice(start, end));
        const direct = Number.isInteger(index) && index >= 0 && index < level.length ? level[index] : undefined;
        found =
          direct && direct.path[direct.path.length - 1] === index
            ? direct
            : level.find((item) => item.path[item.path.length - 1] === index);
        if (!found || found.disabled || found.divider) return;
        level = found.children ?? [];
        if (dot === -1) break;
        start = dot + 1;
      }
      if (found && !found.children) pick(found.path);
    },
  };
  return { items, pick, native };
}

export function SceneMenu({
  value,
  node,
  dispatch,
  title,
  disabled,
}: {
  value: unknown;
  node: string;
  dispatch: SceneDispatch;
  title: string;
  disabled: boolean;
}) {
  const menu = useSceneMenu(value, node, dispatch);
  return (
    <Menu native={menu.native}>
      <MenuButton className="cmux-app-scene-button cmux-app-scene-menu-trigger" label={title} disabled={disabled}>
        <span>{title}</span>
        <SceneSymbol symbol="disclosure.expanded" size={12} className="cmux-app-scene-menu-chevron" />
      </MenuButton>
      <MenuPopup>
        <MenuRows items={menu.items} pick={menu.pick} />
      </MenuPopup>
    </Menu>
  );
}

/** A context menu uses the same nested menu and index paths as a Menu node. Its trigger is anchored
 * at the pointer; closing restores the original control. Both native and page menus share rows. */
export function SceneContextMenu({
  value,
  node,
  dispatch,
  children,
}: {
  value: unknown;
  node: string;
  dispatch: SceneDispatch;
  children: ReactNode;
}) {
  const menu = useSceneMenu(value, node, dispatch);
  const [point, setPoint] = useState<{ x: number; y: number }>();
  const target = useRef<HTMLElement | null>(null);
  const isOpen = point !== undefined;
  useEffect(() => {
    if (!isOpen) return;
    const doc = target.current?.ownerDocument ?? document;
    const stop = onPageVisibilityChange((hidden) => {
      if (hidden) setPoint(undefined);
    }, doc);
    if (isPageHidden(doc)) setPoint(undefined);
    return stop;
  }, [isOpen]);
  return (
    <Menu
      open={point !== undefined}
      onOpenChange={(open) => {
        if (!open) setPoint(undefined);
      }}
      native={menu.native}
    >
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- Relays context-menu keys from the focusable scene control inside, as ui/ContextMenu does; this wrapper is not a separate control. */}
      <div
        className="cmux-app-scene-context"
        data-popup-open={point ? "" : undefined}
        onContextMenu={(event) => {
          // An inner scene node owns its own context menu.
          if (event.defaultPrevented || !menu.items.length || isPageHidden(event.currentTarget.ownerDocument)) return;
          event.preventDefault();
          event.stopPropagation();
          target.current =
            event.target instanceof HTMLElement ? event.target.closest<HTMLElement>("button,input,[tabindex]") : null;
          setPoint({ x: event.clientX, y: event.clientY });
        }}
        onKeyDown={(event) => {
          if (
            event.defaultPrevented ||
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            isPageHidden(event.currentTarget.ownerDocument)
          ) {
            return;
          }
          const isContextKey =
            event.key === "ContextMenu" && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
          const isShiftF10 = event.key === "F10" && event.shiftKey && !event.metaKey && !event.ctrlKey && !event.altKey;
          if (!isContextKey && !isShiftF10) return;
          event.preventDefault();
          event.stopPropagation();
          target.current = event.target as HTMLElement;
          const box = target.current.getBoundingClientRect();
          setPoint({ x: box.left, y: box.bottom });
        }}
      >
        {children}
      </div>
      {point ? (
        <span className="cmux-app-scene-context-anchor" style={{ left: point.x, top: point.y }} aria-hidden="true">
          <MenuButton className="cmux-app-scene-context-trigger" label="">
            {null}
          </MenuButton>
        </span>
      ) : null}
      <MenuPopup atPointer finalFocus={target}>
        <MenuRows items={menu.items} pick={menu.pick} />
      </MenuPopup>
    </Menu>
  );
}
