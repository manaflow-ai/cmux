// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  isValidElement,
  useImperativeHandle,
  useRef,
  type ForwardRefExoticComponent,
  type HTMLAttributes,
  type JSX,
  type KeyboardEvent,
  type ReactNode,
  type RefAttributes,
} from "react";

import { cx } from "./internal/cx";
import { usePress } from "./internal/press";
import { useRefraction } from "./internal/refraction";

export interface ToolbarItem {
  /** Names the button: shown beside its icon, or read out in its place. */
  label: string;
  icon?: ReactNode;
  onSelect?: () => void;
  /** Makes it a link, which opens as any link does: in a new tab, copied, read out as one. */
  href?: string;
  /** Where the link opens, as an anchor's `target`. */
  target?: string;
  disabled?: boolean;
  /** Marks a button that's switched on, as a view that's showing. */
  pressed?: boolean;
}

/**
 * A group of buttons that share one piece of glass, anything else to sit in
 * the bar as it is (a title, a search field, a segmented control), or
 * `"spacer"`, which pushes what follows to the far end.
 */
export type ToolbarEntry = ToolbarItem[] | ReactNode | "spacer";

export interface ToolbarProps extends HTMLAttributes<HTMLDivElement> {
  items: ToolbarEntry[];
}

export interface ToolbarTitleProps extends Omit<HTMLAttributes<HTMLDivElement>, "title"> {
  /** What the window shows: a folder, a page, who a conversation is with. */
  title: ReactNode;
  /** A line under it that says more: how many items, where it is. */
  subtitle?: ReactNode;
}

/**
 * A window's title in its toolbar, as on macOS: a line of bold type, with a
 * smaller line under it if there's more to say. Too long for the room it has,
 * it's cut short.
 */
export const ToolbarTitle: ForwardRefExoticComponent<ToolbarTitleProps & RefAttributes<HTMLDivElement>> = /* @__PURE__ */ forwardRef<
  HTMLDivElement,
  ToolbarTitleProps
>(function ToolbarTitle({ title, subtitle, className, ...props }, ref) {
  return (
    <div ref={ref} className={cx("lg-toolbar-title", className)} {...props}>
      <span className="lg-toolbar-title-text">{title}</span>
      {subtitle != null && subtitle !== false && <span className="lg-toolbar-subtitle">{subtitle}</span>}
    </div>
  );
});

const isGroup = (entry: ToolbarEntry): entry is ToolbarItem[] =>
  Array.isArray(entry) && entry.every((item) => item != null && typeof item === "object" && !isValidElement(item) && "label" in item);

function Group({ items }: { items: ToolbarItem[] }) {
  const ref = useRef<HTMLDivElement>(null);
  usePress(ref);
  useRefraction(ref);
  return (
    <div ref={ref} role="group" className="lg-glass lg-toolbar-group">
      {items.map((item, index) => {
        const shared = {
          className: "lg-toolbar-item",
          "aria-label": item.icon == null ? undefined : item.label,
          title: item.icon == null ? undefined : item.label,
          onClick: item.onSelect,
          children: item.icon ?? item.label,
        };
        return item.href != null && !item.disabled ? (
          <a key={index} href={item.href} target={item.target} rel={item.target === "_blank" ? "noopener" : undefined} draggable={false} {...shared} />
        ) : (
          <button key={index} type="button" aria-pressed={item.pressed} disabled={item.disabled} {...shared} />
        );
      })}
    </div>
  );
}

/**
 * The bar across the top of a window, as on macOS: its buttons gathered into
 * groups that each float on their own piece of glass.
 */
export const Toolbar: ForwardRefExoticComponent<ToolbarProps & RefAttributes<HTMLDivElement>> = /* @__PURE__ */ forwardRef<
  HTMLDivElement,
  ToolbarProps
>(function Toolbar({ items, className, onKeyDown, ...props }, forwardedRef) {
  const ref = useRef<HTMLDivElement>(null);
  useImperativeHandle(forwardedRef, () => ref.current!);

  // Tab stops at each of its buttons in turn, as on macOS. The arrows move
  // between them too, as in any toolbar. Fields and controls with arrows of
  // their own keep them.
  const step = (event: KeyboardEvent<HTMLDivElement>) => {
    onKeyDown?.(event);
    if (event.defaultPrevented || !(event.target as Element).matches(".lg-toolbar-item")) return;
    // Towards the end of the line, which on a right-to-left page is the left.
    const forward = getComputedStyle(ref.current!).direction === "rtl" ? "ArrowLeft" : "ArrowRight";
    const back = forward === "ArrowLeft" ? "ArrowRight" : "ArrowLeft";
    const by = event.key === forward ? 1 : event.key === back ? -1 : 0;
    const edge = event.key === "Home" ? 0 : event.key === "End" ? -1 : null;
    if (!by && edge === null) return;
    const buttons = [...ref.current!.querySelectorAll<HTMLElement>(".lg-toolbar-item:not(:disabled)")];
    const to = edge === null ? buttons[buttons.indexOf(event.target as HTMLElement) + by] : buttons.at(edge);
    if (!to) return;
    event.preventDefault();
    to.focus();
  };

  return (
    <div
      ref={ref}
      role="toolbar"
      className={cx("lg-toolbar", className)}
      onKeyDown={step}
      {...props}
    >
      {items.map((entry, index) =>
        entry === "spacer" ? (
          <span key={index} className="lg-toolbar-spacer" />
        ) : isGroup(entry) ? (
          <Group key={index} items={entry} />
        ) : (
          <div key={index} className="lg-toolbar-slot">
            {entry}
          </div>
        ),
      )}
    </div>
  );
});
