// The heading outline rail: one short dash per heading at the left of the document, shorter and
// further in for deeper levels, the reader's current section brighter. Pointing at the rail (or a
// click, or Return on it) opens the table of contents over it, the headings by name; a heading there
// scrolls to its section. A file with fewer than two headings shows no rail. The contents stay
// mounted while closed (inert, hidden), so opening and closing both animate (styles.css). A long
// outline stays within a set height: the rail and the list scroll to keep the current heading in
// sight, and an edge with more headings beyond it fades out.
import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type KeyboardEvent,
  type MouseEvent,
} from "react";
import { focusRoute } from "../../ui/focusRoute";
import type { Strings } from "../shared/i18n";
import type { Outline } from "./outline";
import { L } from "./strings";

/** How the panel is open: by pointing (closes when the pointer leaves) or pinned by a click. */
type OpenState = "hover" | "pinned" | null;

/** Marks the edges of a scrolling box that have more beyond them (`data-more-above`, `data-more-below`), which styles.css fades. */
function markEdges(box: HTMLElement | null): void {
  if (!box) return;
  box.toggleAttribute("data-more-above", box.scrollTop > 0);
  box.toggleAttribute("data-more-below", box.scrollTop + box.clientHeight < box.scrollHeight - 1);
}

/** Scrolls a box so its child at `index` sits in the middle, as far as the box can scroll. */
function centerChild(box: HTMLElement | null, index: number): void {
  const child = box?.children[index] as HTMLElement | undefined;
  if (!box || !child) return;
  if (box.scrollHeight > box.clientHeight)
    box.scrollTop = child.offsetTop - (box.clientHeight - child.offsetHeight) / 2;
  markEdges(box);
}

export function OutlineRail({ outline, strings }: { outline: Outline; strings: Strings }) {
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
  // Opened by Return or Space on the rail: the card covers the rail, so the focus moves to the current heading.
  const [focusList, setFocusList] = useState(false);
  const show = headings.length >= 2;
  // Above the first heading the reader is in the first section: its dash and row are the current ones.
  const current = Math.max(active, 0);
  useEffect(() => (show ? outline.attach() : undefined), [outline, show]);
  // The rail's box is centered in the page (styles.css): the nav tells it how far down the page it
  // starts, again whenever its height changes (the window, or a note above the document).
  useLayoutEffect(() => {
    const element = nav.current;
    if (!show || !element) return;
    const place = () => element.style.setProperty("--md-outline-nav-top", `${element.getBoundingClientRect().top}px`);
    place();
    const observer = new ResizeObserver(place);
    observer.observe(element);
    return () => observer.disconnect();
  }, [show]);
  // The rail follows the reader; the list shows the current heading each time it opens.
  useLayoutEffect(() => centerChild(rail.current, current), [current, headings]);
  useLayoutEffect(() => {
    if (open) centerChild(list.current, current);
  }, [open, current, headings]);
  useEffect(() => {
    if (!focusList || open !== "pinned") return;
    setFocusList(false);
    const target =
      list.current?.querySelector<HTMLElement>("[aria-current]") ?? list.current?.querySelector<HTMLElement>("button");
    focusRoute(target ?? null, "person", "Return on the outline rail opened the contents");
  }, [focusList, open]);
  if (!show) return null;
  const top = Math.min(...headings.map((heading) => heading.level));
  const label = strings.t(L.outlineLabel);
  const close = (focusRail: boolean) => {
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
    <div className="md-outline-host">
      {/* oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape closes the contents from any of its buttons, and leaving the outline closes a hover-opened panel. */}
      <nav
        ref={nav}
        className="md-outline"
        aria-label={label}
        data-open={open ?? undefined}
        data-from={state.from ?? undefined}
        onPointerLeave={() => setOpen((state) => (state === "hover" ? null : state))}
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
              key={`${heading.pos}:${heading.slug}`}
              className="md-outline-dash"
              data-depth={Math.min(heading.level - top, 3)}
              data-active={index === current || undefined}
            />
          ))}
        </button>
        <div className="md-outline-panel" inert={!open} aria-hidden={!open || undefined}>
          <ol className="md-outline-list" ref={list} onScroll={(event) => markEdges(event.currentTarget)}>
            {headings.map((heading, index) => (
              <li key={`${heading.pos}:${heading.slug}`}>
                <button
                  type="button"
                  className="md-outline-item"
                  data-depth={Math.min(heading.level - top, 3)}
                  aria-current={index === current ? "location" : undefined}
                  onClick={(event) => {
                    // The card covers the dashes: a pointer click over the rail's column still pins, as on the rail.
                    const edge = rail.current?.getBoundingClientRect().right ?? 0;
                    if (event.detail > 0 && event.clientX < edge) {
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
}
