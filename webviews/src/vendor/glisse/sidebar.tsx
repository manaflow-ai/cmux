// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  cloneElement,
  createContext,
  forwardRef,
  useCallback,
  useContext,
  useEffect,
  useId,
  useImperativeHandle,
  useMemo,
  useRef,
  useState,
  type ButtonHTMLAttributes,
  type CSSProperties,
  type ForwardRefExoticComponent,
  type HTMLAttributes,
  type KeyboardEvent,
  type LiHTMLAttributes,
  type MouseEvent,
  type ReactElement,
  type ReactNode,
  type RefAttributes,
} from "react";
import { createPortal, flushSync } from "react-dom";

import { Button, type ButtonProps } from "./button";
import { useControllable } from "./internal/controllable";
import { cx } from "./internal/cx";
import { useLayout } from "./internal/layout";
import { useRefraction } from "./internal/refraction";

/** How a sidebar gets out of the way: off the edge, down to its icons, or not at all. */
export type SidebarCollapsible = "offcanvas" | "icon" | "none";

export interface SidebarContextValue {
  /** `open` in a word, for styling. */
  state: "expanded" | "collapsed";
  open: boolean;
  setOpen: (open: boolean) => void;
  /** Whether it's shown over the content, where there's no room beside it. */
  openMobile: boolean;
  setOpenMobile: (open: boolean) => void;
  /** Whether there's no room beside the content, and it lies over it instead. */
  isMobile: boolean;
  toggleSidebar: () => void;
}

interface Shared extends SidebarContextValue {
  /** The sidebar's id, for what shows and hides it to point at. */
  id: string;
}

const SidebarContext = createContext<Shared | null>(null);

/** The sidebar's state, and what changes it, anywhere under a `SidebarProvider`. */
export function useSidebar(): SidebarContextValue {
  const context = useContext(SidebarContext);
  if (!context) throw new Error("useSidebar must be used within a SidebarProvider.");
  return context;
}

export interface SidebarProviderProps extends HTMLAttributes<HTMLDivElement> {
  /** Whether the sidebar starts open, when uncontrolled. */
  defaultOpen?: boolean;
  /** Whether the sidebar is open, when controlled. */
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
  /** The key that, held with ⌘ or Ctrl, shows and hides it. `false` for none. */
  shortcut?: string | false;
  /** Narrower than this many px, the sidebar lies over the content rather than beside it. */
  breakpoint?: number;
}

/**
 * Holds a sidebar and the content beside it, and whether the sidebar is open:
 * what `SidebarTrigger` and `useSidebar` reach.
 */
export const SidebarProvider: ForwardRefExoticComponent<SidebarProviderProps & RefAttributes<HTMLDivElement>> =
  /* @__PURE__ */ forwardRef<HTMLDivElement, SidebarProviderProps>(function SidebarProvider(
    { defaultOpen = true, open: controlled, onOpenChange, shortcut = "b", breakpoint = 768, className, children, ...props },
    forwardedRef,
  ) {
    const ref = useRef<HTMLDivElement>(null);
    useImperativeHandle(forwardedRef, () => ref.current!);
    const id = useId();
    const [open, setOpen] = useControllable(controlled, defaultOpen, onOpenChange);
    const [openMobile, setOpenMobile] = useState(false);
    const [isMobile, setIsMobile] = useState(false);

    // By its own width, not the window's: it may be a pane of a larger page.
    useLayout(() => {
      const wrapper = ref.current!;
      const narrow = () => wrapper.offsetWidth > 0 && wrapper.offsetWidth < breakpoint;
      let was = narrow();
      let settled = 0;
      setIsMobile(was);
      if (typeof ResizeObserver === "undefined") return;
      // A window being resized isn't a sidebar being closed: where the width
      // crosses the breakpoint the layout changes in that same frame, and
      // without the slide that a press plays.
      const observer = new ResizeObserver(() => {
        const now = narrow();
        if (now === was) return;
        was = now;
        wrapper.setAttribute("data-resizing", "");
        flushSync(() => setIsMobile(now));
        cancelAnimationFrame(settled);
        settled = requestAnimationFrame(() => {
          settled = requestAnimationFrame(() => wrapper.removeAttribute("data-resizing"));
        });
      });
      observer.observe(wrapper);
      return () => {
        observer.disconnect();
        cancelAnimationFrame(settled);
        wrapper.removeAttribute("data-resizing");
      };
    }, [breakpoint]);

    const toggleSidebar = useCallback(() => {
      if (isMobile) setOpenMobile((now) => !now);
      else setOpen(!open);
    }, [isMobile, open, setOpen]);

    useEffect(() => {
      if (!shortcut) return;
      const pressed = (event: globalThis.KeyboardEvent) => {
        if (event.key.toLowerCase() !== shortcut.toLowerCase() || !(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey)
          return;
        event.preventDefault();
        toggleSidebar();
      };
      window.addEventListener("keydown", pressed);
      return () => window.removeEventListener("keydown", pressed);
    }, [shortcut, toggleSidebar]);

    const context = useMemo<Shared>(
      () => ({ id, state: open ? "expanded" : "collapsed", open, setOpen, openMobile, setOpenMobile, isMobile, toggleSidebar }),
      [id, open, setOpen, openMobile, isMobile, toggleSidebar],
    );

    return (
      <SidebarContext.Provider value={context}>
        <div ref={ref} className={cx("lg-sidebar-wrapper", className)} data-state={context.state} {...props}>
          {children}
        </div>
      </SidebarContext.Provider>
    );
  });

interface Within {
  collapsible: SidebarCollapsible;
  /** Whether it's down to its icons. */
  icons: boolean;
  value: string | null;
  select: (value: string) => void;
  /** Where a trigger written inside it goes: over the panel, so that it stays when the panel leaves. */
  bar?: HTMLElement | null;
  /** Says that there is such a trigger, until what it returns is called. */
  claim?: () => () => void;
}

const WithinContext = createContext<Within>({ collapsible: "none", icons: false, value: null, select: () => {} });

export interface SidebarProps extends Omit<HTMLAttributes<HTMLElement>, "defaultValue" | "onChange"> {
  /** The edge of the content it's on. Put it after the content for `"end"`. */
  side?: "start" | "end";
  /** How it collapses: off the edge, as on macOS, down to a rail of its icons, or not at all. */
  collapsible?: SidebarCollapsible;
  /** The open row's `value`, when controlled. */
  value?: string | null;
  /** The row open to start with, when uncontrolled. */
  defaultValue?: string | null;
  onValueChange?: (value: string) => void;
}

const ROW = "[data-lg-sidebar-row]";

/**
 * A column of glass down the side of a window that lists where to go, as a
 * macOS or iPadOS sidebar does. It's put together from its parts: a header, a
 * scrolling `SidebarContent` of groups of rows, and a footer.
 */
export const Sidebar: ForwardRefExoticComponent<SidebarProps & RefAttributes<HTMLElement>> = /* @__PURE__ */ forwardRef<
  HTMLElement,
  SidebarProps
>(function Sidebar(
  { side = "start", collapsible: asked = "offcanvas", value: controlled, defaultValue = null, onValueChange, className, onKeyDown, children, ...props },
  forwardedRef,
) {
  const ref = useRef<HTMLElement>(null);
  useImperativeHandle(forwardedRef, () => ref.current!);
  useRefraction(ref);
  const shared = useContext(SidebarContext);
  // With nothing to open and close it, it stays as it is.
  const collapsible = shared ? asked : "none";
  const isMobile = !!shared?.isMobile && collapsible !== "none";
  const open = isMobile ? shared!.openMobile : collapsible === "none" || shared!.open;
  const icons = !open && collapsible === "icon" && !isMobile;

  const [bar, setBar] = useState<HTMLElement | null>(null);
  const [triggers, setTriggers] = useState(0);
  const claim = useCallback(() => {
    setTriggers((count) => count + 1);
    return () => setTriggers((count) => count - 1);
  }, []);
  const [own, setOwn] = useState(defaultValue);
  const value = controlled === undefined ? own : controlled;
  // The latest one given is the one told, without each new one having every row drawn again.
  const told = useRef(onValueChange);
  told.current = onValueChange;
  const select = (next: string) => {
    if (controlled === undefined) setOwn(next);
    if (next !== value) told.current?.(next);
    // Over the content, it's in the way of what was just opened.
    if (isMobile) shared!.setOpenMobile(false);
  };

  // Over the content it takes the keyboard while it's there, and Escape
  // closes it; what was focused before it has the keyboard back.
  useEffect(() => {
    if (!isMobile || !open) return;
    const before = document.activeElement as HTMLElement | null;
    const panel = ref.current!;
    if (!panel.contains(before)) (panel.querySelector<HTMLElement>(`${ROW}[aria-current]`) ?? panel).focus({ preventScroll: true });
    const pressed = (event: globalThis.KeyboardEvent) => {
      if (event.key === "Escape" && !event.defaultPrevented) shared!.setOpenMobile(false);
    };
    document.addEventListener("keydown", pressed);
    return () => {
      document.removeEventListener("keydown", pressed);
      if (panel.contains(document.activeElement)) before?.focus?.({ preventScroll: true });
    };
  }, [isMobile, open, shared]);

  // Gone off the edge, it can't keep the keyboard: its trigger takes it.
  useEffect(() => {
    const panel = ref.current!;
    if (open || collapsible !== "offcanvas" || !panel.contains(document.activeElement)) return;
    const trigger = [...document.querySelectorAll<HTMLElement>("[aria-controls]")].find(
      (button) => button.getAttribute("aria-controls") === panel.id,
    );
    if (trigger) trigger.focus({ preventScroll: true });
    else (document.activeElement as HTMLElement).blur();
  }, [open, collapsible]);

  // The arrows move between its rows, as in a macOS sidebar; left and right
  // close and open a row that holds others (see SidebarMenuButton), and left
  // from one of those goes back to it.
  const step = (event: KeyboardEvent<HTMLElement>) => {
    onKeyDown?.(event);
    if (event.defaultPrevented) return;
    const at = (event.target as HTMLElement).closest<HTMLElement>(ROW);
    if (!at) return;
    const by = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
    const edge = event.key === "Home" ? 0 : event.key === "End" ? -1 : null;
    const back = event.key === (getComputedStyle(at).direction === "rtl" ? "ArrowRight" : "ArrowLeft");
    let to: HTMLElement | null | undefined;
    if (by || edge !== null) {
      const rows = [...ref.current!.querySelectorAll<HTMLElement>(ROW)].filter((row) => !row.closest("[data-lg-collapsed]"));
      to = edge === null ? rows[rows.indexOf(at) + by] : rows.at(edge);
    } else if (back) {
      to = at.closest(".lg-sidebar-menu-sub")?.closest(".lg-sidebar-menu-item")?.querySelector<HTMLElement>(ROW);
    }
    if (!to) return;
    event.preventDefault();
    to.focus();
  };

  const within = useMemo<Within>(
    () => ({ collapsible, icons, value, select, bar: shared && collapsible !== "none" ? bar : undefined, claim }),
    [collapsible, icons, value, controlled === undefined, isMobile, bar, shared],
  );

  return (
    <WithinContext.Provider value={within}>
      <div
        className="lg-sidebar"
        data-state={open ? "expanded" : "collapsed"}
        data-collapsible={collapsible}
        data-side={side}
        data-mobile={isMobile ? "" : undefined}
        data-trigger={triggers > 0 ? "" : undefined}
      >
        {isMobile && <div className="lg-sidebar-scrim" aria-hidden onClick={() => shared!.setOpenMobile(false)} />}
        <div ref={setBar} className="lg-sidebar-bar" />
        <nav
          ref={ref}
          id={shared?.id}
          tabIndex={isMobile ? -1 : undefined}
          className={cx("lg-glass", "lg-sidebar-panel", className)}
          onKeyDown={step}
          {...props}
        >
          {children}
        </nav>
      </div>
    </WithinContext.Provider>
  );
});

const sidebarIcon = (
  <svg width="18" height="18" viewBox="0 0 18 18" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinejoin="round" aria-hidden>
    <rect x="2.25" y="3.75" width="13.5" height="10.5" rx="2.75" />
    <path d="M6.75 3.75v10.5" />
  </svg>
);

const chevron = (
  <svg className="lg-sidebar-chevron" width="10" height="10" viewBox="0 0 10 10" fill="none" stroke="currentColor" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
    <path d="m3.5 1.5 3.5 3.5-3.5 3.5" />
  </svg>
);

/**
 * A glass button that shows and hides the sidebar. In the sidebar's header it's
 * the window's own: it rides the panel's corner as that slides away and stops
 * at the content's. In the content's toolbar it stays where it is.
 */
export const SidebarTrigger: ForwardRefExoticComponent<ButtonProps & RefAttributes<HTMLButtonElement>> = /* @__PURE__ */ forwardRef<
  HTMLButtonElement,
  ButtonProps
>(function SidebarTrigger({ icon = sidebarIcon, className, onClick, ...props }, ref) {
  const { id, isMobile, open, openMobile, toggleSidebar } = useSidebar() as Shared;
  const { bar, claim } = useContext(WithinContext);
  const own = bar !== undefined;
  useEffect(() => (own ? claim!() : undefined), [own, claim]);
  const shown = isMobile ? openMobile : open;
  const button = (
    <Button
      ref={ref}
      icon={icon}
      aria-label="Toggle Sidebar"
      aria-controls={id}
      aria-expanded={shown}
      className={cx("lg-sidebar-trigger", className)}
      onClick={(event) => {
        onClick?.(event);
        if (!event.defaultPrevented) toggleSidebar();
      }}
      {...props}
    />
  );
  if (bar === undefined) return button;
  return (
    <>
      <span className="lg-sidebar-trigger-slot" aria-hidden />
      {bar && createPortal(button, bar)}
    </>
  );
});

type DivProps = HTMLAttributes<HTMLDivElement>;
type Div = ForwardRefExoticComponent<DivProps & RefAttributes<HTMLDivElement>>;

const part = (name: string, className: string): Div => {
  const Part = forwardRef<HTMLDivElement, DivProps>(({ className: more, ...props }, ref) => (
    <div ref={ref} className={cx(className, more)} {...props} />
  ));
  Part.displayName = name;
  return Part;
};

/** The content beside the sidebar, which takes the room it leaves. */
export const SidebarInset: ForwardRefExoticComponent<HTMLAttributes<HTMLElement> & RefAttributes<HTMLElement>> =
  /* @__PURE__ */ forwardRef<HTMLElement, HTMLAttributes<HTMLElement>>(function SidebarInset({ className, ...props }, ref) {
    return <main ref={ref} className={cx("lg-sidebar-inset", className)} {...props} />;
  });

/** Stays at the sidebar's top: a search field, a title, an account. */
export const SidebarHeader: Div = /* @__PURE__ */ part("SidebarHeader", "lg-sidebar-header");
/** Stays at the sidebar's foot. */
export const SidebarFooter: Div = /* @__PURE__ */ part("SidebarFooter", "lg-sidebar-footer");
/** The sidebar's groups, which scroll between its header and footer. */
export const SidebarContent: Div = /* @__PURE__ */ part("SidebarContent", "lg-sidebar-content");

/** A line between two parts of the sidebar. */
export const SidebarSeparator: ForwardRefExoticComponent<HTMLAttributes<HTMLHRElement> & RefAttributes<HTMLHRElement>> =
  /* @__PURE__ */ forwardRef<HTMLHRElement, HTMLAttributes<HTMLHRElement>>(function SidebarSeparator({ className, ...props }, ref) {
    return <hr ref={ref} className={cx("lg-sidebar-separator", className)} {...props} />;
  });

interface Disclosure {
  collapsible: boolean;
  open: boolean;
  toggle: (open?: boolean) => void;
  /** Ids for what's shown and hidden, and for what names it. */
  content: string;
  label: string;
}

interface Collapses {
  /** Lets what's inside it be shown and hidden. */
  collapsible?: boolean;
  /** Whether what's inside it shows to start with, when uncontrolled. */
  defaultOpen?: boolean;
  /** Whether what's inside it shows, when controlled. */
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}

function useDisclosure({ collapsible = false, defaultOpen = true, open: controlled, onOpenChange }: Collapses): Disclosure {
  const id = useId();
  const [open, setOpen] = useControllable(controlled, defaultOpen, onOpenChange);
  return useMemo(
    () => ({
      collapsible,
      open: open || !collapsible,
      toggle: (to = !open) => {
        if (collapsible && to !== open) setOpen(to);
      },
      content: `${id}content`,
      label: `${id}label`,
    }),
    [collapsible, open, setOpen, id],
  );
}

// What a group or a row shows and hides: it closes by its height, and can't
// be reached while it's closed.
function Collapse({ of, children }: { of: Disclosure; children: ReactNode }) {
  const { icons } = useContext(WithinContext);
  if (!of.collapsible) return <>{children}</>;
  const open = of.open || icons;
  return (
    <div className="lg-sidebar-collapse" data-lg-collapsed={open ? undefined : ""}>
      {children}
    </div>
  );
}

const GroupContext = createContext<Disclosure | null>(null);

export interface SidebarGroupProps extends DivProps, Collapses {}

/** A section of the sidebar: a `SidebarGroupLabel` over a `SidebarGroupContent`. With `collapsible`, its label shows and hides its content. */
export const SidebarGroup: ForwardRefExoticComponent<SidebarGroupProps & RefAttributes<HTMLDivElement>> = /* @__PURE__ */ forwardRef<
  HTMLDivElement,
  SidebarGroupProps
>(function SidebarGroup({ collapsible, defaultOpen, open, onOpenChange, className, ...props }, ref) {
  const disclosure = useDisclosure({ collapsible, defaultOpen, open, onOpenChange });
  return (
    <GroupContext.Provider value={disclosure}>
      <div ref={ref} className={cx("lg-sidebar-group", className)} data-open={disclosure.open ? "" : undefined} {...props} />
    </GroupContext.Provider>
  );
});

/** A group's heading. In a collapsible group it's the button that shows and hides the group's content. */
export const SidebarGroupLabel: Div = /* @__PURE__ */ forwardRef<HTMLDivElement, DivProps>(function SidebarGroupLabel(
  { className, children, onClick, ...props },
  ref,
) {
  const group = useContext(GroupContext);
  if (!group?.collapsible) {
    return (
      <div ref={ref} id={group?.label} className={cx("lg-sidebar-group-label", className)} onClick={onClick} {...props}>
        {children}
      </div>
    );
  }
  return (
    <button
      ref={ref as never}
      type="button"
      id={group.label}
      className={cx("lg-sidebar-group-label", className)}
      data-lg-sidebar-row=""
      aria-expanded={group.open}
      aria-controls={group.content}
      onClick={(event) => {
        onClick?.(event as unknown as MouseEvent<HTMLDivElement>);
        if (!event.defaultPrevented) group.toggle();
      }}
      {...(props as ButtonHTMLAttributes<HTMLButtonElement>)}
    >
      <span>{children}</span>
      {chevron}
    </button>
  );
});

type ButtonPart = ForwardRefExoticComponent<ButtonHTMLAttributes<HTMLButtonElement> & RefAttributes<HTMLButtonElement>>;

/** A small button in a group's heading, at its far end: to add to the group, say. Give it an `aria-label`. */
export const SidebarGroupAction: ButtonPart = /* @__PURE__ */ forwardRef<HTMLButtonElement, ButtonHTMLAttributes<HTMLButtonElement>>(
  function SidebarGroupAction({ className, type = "button", ...props }, ref) {
    return <button ref={ref} type={type} className={cx("lg-sidebar-group-action", className)} {...props} />;
  },
);

/** What a group holds under its label: a `SidebarMenu`, most often. */
export const SidebarGroupContent: Div = /* @__PURE__ */ forwardRef<HTMLDivElement, DivProps>(function SidebarGroupContent(
  { className, ...props },
  ref,
) {
  const group = useContext(GroupContext);
  const content = <div ref={ref} id={group?.content} className={cx("lg-sidebar-group-content", className)} {...props} />;
  return group ? <Collapse of={group}>{content}</Collapse> : content;
});

/** A list of rows. */
export const SidebarMenu: ForwardRefExoticComponent<HTMLAttributes<HTMLUListElement> & RefAttributes<HTMLUListElement>> =
  /* @__PURE__ */ forwardRef<HTMLUListElement, HTMLAttributes<HTMLUListElement>>(function SidebarMenu({ className, ...props }, ref) {
    return <ul ref={ref} className={cx("lg-sidebar-menu", className)} {...props} />;
  });

const ItemContext = createContext<Disclosure | null>(null);

export interface SidebarMenuItemProps extends LiHTMLAttributes<HTMLLIElement>, Collapses {}

/**
 * One row of a menu: a `SidebarMenuButton`, and beside it a badge or an
 * action. With `collapsible`, it gets a chevron that shows and hides the
 * `SidebarMenuSub` under it.
 */
export const SidebarMenuItem: ForwardRefExoticComponent<SidebarMenuItemProps & RefAttributes<HTMLLIElement>> =
  /* @__PURE__ */ forwardRef<HTMLLIElement, SidebarMenuItemProps>(function SidebarMenuItem(
    { collapsible, defaultOpen, open, onOpenChange, className, children, ...props },
    ref,
  ) {
    const disclosure = useDisclosure({ collapsible, defaultOpen, open, onOpenChange });
    return (
      <ItemContext.Provider value={disclosure}>
        <li ref={ref} className={cx("lg-sidebar-menu-item", className)} data-open={disclosure.collapsible && disclosure.open ? "" : undefined} {...props}>
          {children}
          {disclosure.collapsible && (
            // Named by its row, and out of the tab order: the row's arrow keys do the same.
            <button
              type="button"
              className="lg-sidebar-menu-disclosure"
              tabIndex={-1}
              aria-labelledby={disclosure.label}
              aria-expanded={disclosure.open}
              aria-controls={disclosure.content}
              onClick={() => disclosure.toggle()}
            >
              {chevron}
            </button>
          )}
        </li>
      </ItemContext.Provider>
    );
  });

// What's drawn in place of the part's own element: a link, or a router's.
function slot(render: ReactElement | undefined, props: Record<string, unknown>, children: ReactNode): ReactElement {
  if (!render) {
    return (
      <button type="button" {...props}>
        {children}
      </button>
    );
  }
  const theirs = render.props as Record<string, unknown>;
  const merged: Record<string, unknown> = { ...props };
  for (const [name, value] of Object.entries(theirs)) {
    const ours = props[name];
    if (name === "className") merged[name] = cx(ours as string, value as string);
    else if (name === "style") merged[name] = { ...(ours as CSSProperties), ...(value as CSSProperties) };
    else if (/^on[A-Z]/.test(name) && typeof ours === "function" && typeof value === "function") {
      merged[name] = (...args: unknown[]) => {
        value(...args);
        ours(...args);
      };
    } else if (value !== undefined) merged[name] = value;
  }
  return cloneElement(render, merged, children ?? (theirs.children as ReactNode));
}

interface Row {
  /** Marks it as the open row. Or give the row a `value`, and the `Sidebar` the open one's. */
  isActive?: boolean;
  /** What it's known by to the `Sidebar`'s `value`, which a press on it sets. */
  value?: string;
  /** An element to draw it as, in place of a button: `<a href="…" />`, or a router's link. */
  render?: ReactElement;
}

function useRow(
  { isActive, value }: Row,
  onClick: ((event: MouseEvent<HTMLButtonElement>) => void) | undefined,
): Record<string, unknown> {
  const within = useContext(WithinContext);
  const active = isActive ?? (value !== undefined && value === within.value);
  return {
    "data-lg-sidebar-row": "",
    "data-active": active ? "" : undefined,
    "aria-current": active ? "page" : undefined,
    onClick: (event: MouseEvent<HTMLButtonElement>) => {
      onClick?.(event);
      if (value !== undefined && !event.defaultPrevented) within.select(value);
    },
  };
}

// The label of a row that's down to its icon, shown beside it while the
// pointer or the keyboard is on it.
function Tip({ of, children }: { of: HTMLElement; children: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  useRefraction(ref);
  const box = of.getBoundingClientRect();
  const rtl = getComputedStyle(of).direction === "rtl";
  const end = of.closest(".lg-sidebar")?.getAttribute("data-side") === "end";
  const style: CSSProperties = { top: box.top + box.height / 2 };
  if (rtl !== end) style.right = window.innerWidth - box.left + 10;
  else style.left = box.right + 10;
  return createPortal(
    <div ref={ref} role="tooltip" className="lg-glass lg-sidebar-tooltip" style={style}>
      {children}
    </div>,
    document.body,
  );
}

export interface SidebarMenuButtonProps extends Omit<ButtonHTMLAttributes<HTMLButtonElement>, "value">, Row {
  /** `lg` is a taller row that holds anything: a picture beside two lines, as a conversation or a city has. */
  size?: "sm" | "default" | "lg";
  /** Its label, shown beside it once the sidebar is down to its icons. */
  tooltip?: ReactNode;
}

/**
 * A row's button: an icon and a label, or anything else. In a row that holds
 * others, → shows them and ← hides them.
 */
export const SidebarMenuButton: ForwardRefExoticComponent<SidebarMenuButtonProps & RefAttributes<HTMLButtonElement>> =
  /* @__PURE__ */ forwardRef<HTMLButtonElement, SidebarMenuButtonProps>(function SidebarMenuButton(
    { isActive, value, render, size = "default", tooltip, className, children, onClick, onKeyDown, ...props },
    forwardedRef,
  ) {
    const ref = useRef<HTMLButtonElement>(null);
    useImperativeHandle(forwardedRef, () => ref.current!);
    const item = useContext(ItemContext);
    const { icons } = useContext(WithinContext);
    // A row that holds others and goes nowhere itself shows and hides them
    // on a press, as its chevron does.
    const parent = !!item?.collapsible && value === undefined && !render && !icons;
    const row = useRow({ isActive, value }, (event) => {
      onClick?.(event);
      if (parent && !event.defaultPrevented) item!.toggle();
    });
    const [tipped, setTipped] = useState(false);
    const tips = tooltip != null && icons;
    const show = tips ? () => setTipped(true) : undefined;
    const hide = tips ? () => setTipped(false) : undefined;

    const keyed = (event: KeyboardEvent<HTMLButtonElement>) => {
      onKeyDown?.(event);
      if (event.defaultPrevented || !item?.collapsible || icons) return;
      const rtl = getComputedStyle(event.currentTarget).direction === "rtl";
      const opens = event.key === (rtl ? "ArrowLeft" : "ArrowRight");
      const closes = event.key === (rtl ? "ArrowRight" : "ArrowLeft");
      if ((opens && !item.open) || (closes && item.open)) {
        event.preventDefault();
        item.toggle(opens);
      }
    };

    return (
      <>
        {slot(
          render,
          {
            ref,
            id: item?.collapsible ? item.label : undefined,
            className: cx("lg-sidebar-menu-button", className),
            "data-size": size === "default" ? undefined : size,
            "aria-expanded": item?.collapsible ? item.open : undefined,
            onKeyDown: keyed,
            onPointerEnter: show,
            onPointerLeave: hide,
            onFocus: show,
            onBlur: hide,
            ...props,
            ...row,
          },
          children,
        )}
        {tips && tipped && ref.current && <Tip of={ref.current}>{tooltip}</Tip>}
      </>
    );
  });

export interface SidebarMenuActionProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  /** Shows it only while the pointer or the keyboard is on its row. */
  showOnHover?: boolean;
}

/** A small button at a row's far end, apart from the row's own: to eject a disk, say. Give it an `aria-label`. */
export const SidebarMenuAction: ForwardRefExoticComponent<SidebarMenuActionProps & RefAttributes<HTMLButtonElement>> =
  /* @__PURE__ */ forwardRef<HTMLButtonElement, SidebarMenuActionProps>(function SidebarMenuAction(
    { showOnHover, className, type = "button", ...props },
    ref,
  ) {
    return (
      <button ref={ref} type={type} className={cx("lg-sidebar-menu-action", className)} data-hover={showOnHover ? "" : undefined} {...props} />
    );
  });

/** A count at a row's far end: unread messages, say. */
export const SidebarMenuBadge: Div = /* @__PURE__ */ part("SidebarMenuBadge", "lg-sidebar-menu-badge");

/** The rows under a row, set in from it. Its `SidebarMenuItem` shows and hides it when that's `collapsible`. */
export const SidebarMenuSub: ForwardRefExoticComponent<HTMLAttributes<HTMLUListElement> & RefAttributes<HTMLUListElement>> =
  /* @__PURE__ */ forwardRef<HTMLUListElement, HTMLAttributes<HTMLUListElement>>(function SidebarMenuSub({ className, ...props }, ref) {
    const item = useContext(ItemContext);
    const list = <ul ref={ref} id={item?.content} className={cx("lg-sidebar-menu-sub", className)} {...props} />;
    return item ? <Collapse of={item}>{list}</Collapse> : list;
  });

/** One of the rows under a row. */
export const SidebarMenuSubItem: ForwardRefExoticComponent<LiHTMLAttributes<HTMLLIElement> & RefAttributes<HTMLLIElement>> =
  /* @__PURE__ */ forwardRef<HTMLLIElement, LiHTMLAttributes<HTMLLIElement>>(function SidebarMenuSubItem({ className, ...props }, ref) {
    return <li ref={ref} className={cx("lg-sidebar-menu-sub-item", className)} {...props} />;
  });

export interface SidebarMenuSubButtonProps extends Omit<ButtonHTMLAttributes<HTMLButtonElement>, "value">, Row {}

/** The button of a row under a row. */
export const SidebarMenuSubButton: ForwardRefExoticComponent<SidebarMenuSubButtonProps & RefAttributes<HTMLButtonElement>> =
  /* @__PURE__ */ forwardRef<HTMLButtonElement, SidebarMenuSubButtonProps>(function SidebarMenuSubButton(
    { isActive, value, render, className, children, onClick, ...props },
    ref,
  ) {
    const row = useRow({ isActive, value }, onClick);
    return slot(render, { ref, className: cx("lg-sidebar-menu-sub-button", className), ...props, ...row }, children);
  });
