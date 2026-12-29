// The heading outline rail: one short dash per heading overlaid on the left margin, flush-left and
// shorter for deeper levels, dash 1 aligned with the opening H1, the current section brighter.
// Pointing at the rail (or a click, or Return on it) opens the table of contents over it, the
// headings by name; a heading there scrolls to its section. A file with fewer than two headings
// shows no rail. The contents stay mounted while closed (inert, hidden), so opening and closing
// both animate (styles.css). A long outline stays within a set height: the rail and the list
// scroll to keep the current heading in sight, and an edge with more headings beyond it fades out.
import {
  memo,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type KeyboardEvent,
  type MouseEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";
import { focusRoute } from "../../ui/focusRoute";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { Strings } from "../shared/i18n";
import { outlineHeadingKeys, type Outline } from "./outline";
import { L } from "./strings";

/** How the panel is open: by pointing (closes when the pointer leaves) or pinned by a click. */
type OpenState = "hover" | "pinned" | null;

/** Marks the edges of a scrolling box that have more beyond them (`data-more-above`, `data-more-below`), which styles.css fades. */
function markEdges(box: HTMLElement | null): void {
  if (!box) return;
  const top = box.scrollTop;
  const moreAbove = top > 0;
  const moreBelow = top + box.clientHeight < box.scrollHeight - 1;
  if (box.hasAttribute("data-more-above") !== moreAbove) box.toggleAttribute("data-more-above", moreAbove);
  if (box.hasAttribute("data-more-below") !== moreBelow) box.toggleAttribute("data-more-below", moreBelow);
}

/** Scrolls a box so its child at `index` sits in the middle, as far as the box can scroll. */
function centerChild(box: HTMLElement | null, index: number): void {
  const child = box?.children[index] as HTMLElement | undefined;
  if (!box || !child) return;
  if (box.scrollHeight > box.clientHeight)
    box.scrollTop = child.offsetTop - (box.clientHeight - child.offsetHeight) / 2;
  markEdges(box);
}

export const OutlineRail = memo(function OutlineRail({ outline, strings }: { outline: Outline; strings: Strings }) {
  const { headings, active } = useSyncExternalStore(outline.subscribe, outline.getState);
  // `from` is how the contents were open before they closed: a docked sidebar closes at once,
  // a floating card plays its exit.
  const [state, setState] = useState<{ open: OpenState; from: OpenState }>({ open: null, from: null });
  const open = state.open;
  const setOpen = (next: OpenState | ((open: OpenState) => OpenState)) =>
    setState((previous) => {
      const value = typeof next === "function" ? next(previous.open) : next;
      return { open: value, from: value ?? previous.open ?? previous.from };
    });
  const nav = useRef<HTMLElement | null>(null);
  const rail = useRef<HTMLButtonElement | null>(null);
  const list = useRef<HTMLOListElement | null>(null);
  const cancelScrollEdgeFrame = useRef<(() => void) | null>(null);
  const pendingEdgeBox = useRef<HTMLElement | null>(null);
  const stopEdgeVisibility = useRef<(() => void) | null>(null);
  useEffect(
    () => () => {
      stopEdgeVisibility.current?.();
      stopEdgeVisibility.current = null;
      cancelScrollEdgeFrame.current?.();
      cancelScrollEdgeFrame.current = null;
      pendingEdgeBox.current = null;
    },
    [],
  );
  const armMarkEdges = (box: HTMLElement) => {
    const doc = box.ownerDocument;
    if (isPageHidden(doc)) {
      pendingEdgeBox.current = box;
      return;
    }
    if (cancelScrollEdgeFrame.current) return;
    const win = doc.defaultView;
    if (win?.requestAnimationFrame) {
      const id = win.requestAnimationFrame(() => {
        cancelScrollEdgeFrame.current = null;
        if (isPageHidden(doc)) {
          pendingEdgeBox.current = box;
          return;
        }
        pendingEdgeBox.current = null;
        if (box.isConnected) markEdges(box);
      });
      cancelScrollEdgeFrame.current = () => win.cancelAnimationFrame?.(id);
    } else {
      pendingEdgeBox.current = null;
      markEdges(box);
    }
  };
  const scheduleMarkEdges = (box: HTMLElement) => {
    pendingEdgeBox.current = box;
    const doc = box.ownerDocument;
    if (!stopEdgeVisibility.current && typeof doc.addEventListener === "function") {
      stopEdgeVisibility.current = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (cancelScrollEdgeFrame.current) {
            cancelScrollEdgeFrame.current();
            cancelScrollEdgeFrame.current = null;
          }
        } else if (pendingEdgeBox.current?.isConnected) {
          armMarkEdges(pendingEdgeBox.current);
        }
      }, doc);
    }
    armMarkEdges(box);
  };
  // Leaving the hover panel while a button is held (e.g. dragging a long outline's scrollbar thumb)
  // keeps it open until the pointer releases outside it.
  const [dragging, setDragging] = useState(false);
  // Opened by Return or Space on the rail: the card covers the rail, so the focus moves to the current heading.
  const [focusList, setFocusList] = useState(false);
  const show = headings.length >= 2;
  // Above the first heading the reader is in the first section: its dash and row are the current ones.
  const current = Math.max(active, 0);
  useEffect(() => (show ? outline.attach() : undefined), [outline, show]);
  // The rail follows the reader; the list shows the current heading each time it opens.
  useLayoutEffect(() => {
    const box = rail.current;
    if (!box) return;
    const doc = box.ownerDocument;
    if (!isPageHidden(doc)) {
      centerChild(box, current);
      return undefined;
    }
    let stopVisibility: (() => void) | undefined;
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      stopVisibility?.();
      stopVisibility = undefined;
      if (box.isConnected) centerChild(box, current);
    }, doc);
    return () => {
      stopVisibility?.();
    };
  }, [current, headings]);
  useLayoutEffect(() => {
    if (!open) return;
    const box = list.current;
    if (!box) return;
    const doc = box.ownerDocument;
    if (!isPageHidden(doc)) {
      centerChild(box, current);
      return undefined;
    }
    let stopVisibility: (() => void) | undefined;
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      stopVisibility?.();
      stopVisibility = undefined;
      if (box.isConnected) centerChild(box, current);
    }, doc);
    return () => {
      stopVisibility?.();
    };
  }, [open, current, headings]);
  useEffect(() => {
    if (!focusList || open !== "pinned") return;
    setFocusList(false);
    const target =
      list.current?.querySelector<HTMLElement>("[aria-current]") ?? list.current?.querySelector<HTMLElement>("button");
    focusRoute(target ?? null, "person", "Return on the outline rail opened the contents");
  }, [focusList, open]);
  useEffect(() => {
    if (!dragging || open !== "hover") return;
    const finish = (event: PointerEvent) => {
      setDragging(false);
      const target = event.target as Node | null;
      if (!target || !nav.current?.contains(target)) {
        setOpen((current) => (current === "hover" ? null : current));
      }
    };
    // ui-allow: closes a hover outline after a scrollbar or pointer drag finishes outside it.
    window.addEventListener("pointerup", finish, true);
    // ui-allow: closes a hover outline if a drag is cancelled outside it.
    window.addEventListener("pointercancel", finish, true);
    return () => {
      window.removeEventListener("pointerup", finish, true);
      window.removeEventListener("pointercancel", finish, true);
    };
  }, [dragging, open]);
  const keys = useMemo(() => outlineHeadingKeys(headings), [headings]);
  const top = useMemo(() => {
    let min = Number.POSITIVE_INFINITY;
    for (let i = 0; i < headings.length; i++) {
      const level = headings[i]!.level;
      if (level < min) min = level;
    }
    return Number.isFinite(min) ? min : 1;
  }, [headings]);
  if (!show) return null;
  const label = strings.t(L.outlineLabel);
  const close = (focusRail: boolean) => {
    setDragging(false);
    setOpen(null);
    if (focusRail) focusRoute(rail.current, "person", "Escape closed the outline contents");
  };
  /** A click on the dashes pins or unpins the contents; from the keyboard (no pointer, `detail` 0) it also moves the focus in. */
  const toggle = (event: MouseEvent) => {
    if (event.detail === 0 && open !== "pinned") setFocusList(true);
    setOpen((value) => (value === "pinned" ? null : "pinned"));
  };
  const onKeyDown = (event: KeyboardEvent) => {
    if (event.key !== "Escape" || !open) return;
    event.stopPropagation();
    close(true);
  };
  return (
    <div className="md-outline-host" data-open={open ?? undefined}>
      {/* oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape closes the contents from any of its buttons, and leaving the outline closes a hover-opened panel. */}
      <nav
        ref={nav}
        className="md-outline"
        aria-label={label}
        data-open={open ?? undefined}
        data-from={state.from ?? undefined}
        onPointerEnter={() => setDragging(false)}
        onPointerLeave={(event: ReactPointerEvent<HTMLElement>) => {
          if (open !== "hover") return;
          if (event.buttons !== 0) {
            setDragging(true);
            return;
          }
          setOpen(null);
        }}
        onKeyDown={onKeyDown}
      >
        <button
          ref={rail}
          type="button"
          className="md-outline-rail"
          aria-label={strings.t(L.outlineShow)}
          aria-expanded={open !== null}
          onPointerEnter={() => setOpen((state) => state ?? "hover")}
          onClick={(event) => toggle(event)}
        >
          {headings.map((heading, index) => (
            <span
              key={keys[index]}
              className="md-outline-dash"
              data-depth={Math.min(heading.level - top, 3)}
              data-active={index === current || undefined}
            />
          ))}
        </button>
        <div className="md-outline-panel" inert={!open} aria-hidden={!open || undefined}>
          <ol className="md-outline-list" ref={list} onScroll={(event) => scheduleMarkEdges(event.currentTarget)}>
            {headings.map((heading, index) => (
              <li key={keys[index]}>
                <button
                  type="button"
                  className="md-outline-item"
                  data-depth={Math.min(heading.level - top, 3)}
                  aria-current={index === current ? "location" : undefined}
                  onClick={(event) => {
                    // The hover card covers the dashes: a pointer click over the left strip before the heading label still pins, as on the rail.
                    const railRect = rail.current?.getBoundingClientRect();
                    const edge = railRect ? Math.min(railRect.right, railRect.left + 14) : 0;
                    if (open === "hover" && event.detail > 0 && event.clientX < edge) {
                      toggle(event);
                      return;
                    }
                    outline.go(heading.slug);
                    close(false);
                  }}
                >
                  {heading.text}
                </button>
              </li>
            ))}
          </ol>
        </div>
      </nav>
    </div>
  );
});
