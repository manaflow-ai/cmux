// A focusable listbox of actions (recent items): one Tab stop, Up/Down/Home/End move, typing a
// letter jumps to the next row starting with it, Return or Space opens, a click opens. Base UI 1.8
// has no standalone listbox, so this is the wrapper's one implementation (aria-activedescendant).
//
// A list longer than LISTBOX_WINDOW_AFTER rows mounts only the rows near its viewport (one viewport
// of overscan each side) and the highlighted row, in list order between spacers, so it costs the
// same at a thousand rows as at ten thousand; windowed rows carry aria-posinset/aria-setsize. Rows
// may differ in height (a steer-queue row with its line and last message): each mounted row's height
// is kept by its key, and a row not yet measured is taken as the measured rows' mean. Each row is a
// memoized component: a highlight change re-renders the two rows it moved between. The list draws
// each mounted row's content and attributes itself and a row compares what they draw, not the
// callbacks' identity: a caller's inline renderItem re-renders no row, and one whose drawn output
// changed (data its closure reads) re-renders that row.
import { flushSync } from "react-dom";
import { observeElementResize } from "./sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";
import {
  memo,
  useCallback,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type ReactNode,
  type Ref,
  type UIEventHandler,
} from "react";
import { cx } from "./cx";
import { useScrollEdges } from "./scrollEdges";
import type { ListCommand } from "./keyStyle";
import { useListKeys } from "./useListKeys";
import { ListboxHeightIndex, listboxSegmentsFromIndex, sameDrawn, type ListboxHeightUpdate } from "./listboxMath";

type ListboxSegment = { start: number; end: number; before: number };

function sameSegments(a: readonly ListboxSegment[], b: readonly ListboxSegment[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    const x = a[i]!;
    const y = b[i]!;
    if (x.start !== y.start || x.end !== y.end || x.before !== y.before) return false;
  }
  return true;
}
import "./popupSurface.css";

export interface ListboxProps<T> {
  items: readonly T[];
  getKey(item: T): string;
  /** The text typeahead matches. */
  textValue(item: T): string;
  /** A row's content; `selected` is that row's own highlight, so a renderer that reads it, not the
   *  list's active index, stays the same function as the highlight moves and no other row draws again. */
  renderItem(item: T, index: number, selected: boolean): ReactNode;
  /** Optional non-interactive heading rendered above an item, outside its option row (e.g. a section title). */
  renderGroupHeader?(item: T, index: number): ReactNode;
  itemAttributes?(item: T, index: number): Record<string, string | undefined>;
  getItemId?(item: T, index: number): string;
  label: string;
  onOpen(item: T): void;
  /** Takes focus when it mounts, so arrows and Return work at once. */
  autoFocus?: boolean;
  className?: string;
  rowClassName?: string;
  /** The row highlighted when it mounts (the chosen one); default the first. */
  initialIndex?: number;
  /** Controlled highlight for fields that keep focus in an editor (slash/@ suggestions). */
  activeIndex?: number;
  onActiveIndexChange?(index: number): void;
  listRef?: Ref<HTMLDivElement>;
  /**
   * A popup list's glass (`ui-popup ui-glass ...`): drawn on an outer shell so the glass, rim and
   * exterior shadow stay outside the rows' edge fade (popupSurface.css `.ui-popup-scroll-shell`).
   */
  shellClassName?: string;
  shellRef?: Ref<HTMLDivElement>;
  empty?: ReactNode;
  /** Content rendered after the rows, such as a loading or status note. */
  footer?: ReactNode;
  "aria-busy"?: boolean;
  id?: string;
  /** The caller's own window (an editor-owned list that keeps its scroll); indices and ids remain
   * full-list values. Without it a list past LISTBOX_WINDOW_AFTER rows windows itself. */
  window?: { start: number; end: number; topSpace: number; bottomSpace: number };
  onScroll?: UIEventHandler<HTMLDivElement>;
}

const TYPEAHEAD_RESET_MS = 700;
/** Up to this many rows all mount (a menu's worth); past it the list windows itself. */
export const LISTBOX_WINDOW_AFTER = 50;

export function Listbox<T>({
  items,
  getKey,
  textValue,
  renderItem,
  renderGroupHeader,
  itemAttributes,
  getItemId,
  label,
  onOpen,
  autoFocus = true,
  className,
  rowClassName,
  initialIndex = 0,
  activeIndex,
  onActiveIndexChange,
  listRef: externalListRef,
  shellClassName,
  shellRef,
  empty,
  footer,
  "aria-busy": ariaBusy,
  id: listId,
  window: visibleWindow,
  onScroll,
}: ListboxProps<T>) {
  const [highlight, setHighlight] = useState(Math.max(0, initialIndex));
  const currentHighlight = activeIndex ?? highlight;
  const setCurrentHighlight = (index: number) => {
    if (activeIndex === undefined) setHighlight(index);
    onActiveIndexChange?.(index);
  };
  const focused = useRef(false);
  const listEdges = useScrollEdges();
  const scroller = useRef<HTMLDivElement | null>(null);
  const attachList = useCallback(
    (element: HTMLDivElement | null) => {
      scroller.current = element;
      listEdges(element);
      if (typeof externalListRef === "function") externalListRef(element);
      else if (externalListRef) externalListRef.current = element;
      if (!element || !autoFocus || focused.current) return;
      focused.current = true;
      element.focus({ preventScroll: true });
    },
    [autoFocus, externalListRef, listEdges],
  );
  const typed = useRef({ text: "", at: 0 });
  const fromHover = useRef(false);
  const id = useId();
  const current = items.length > 0 ? Math.min(currentHighlight, items.length - 1) : -1;
  const activeId = current >= 0 ? (getItemId?.(items[current], current) ?? `${id}-${current}`) : undefined;
  useLayoutEffect(() => {
    if (fromHover.current) {
      fromHover.current = false;
      return;
    }
    if (!activeId) return;
    const doc = scroller.current?.ownerDocument ?? document;
    const reveal = () => {
      if (isPageHidden(doc)) return;
      const element = doc.getElementById(activeId);
      if (!element) return;
      const prev = element.previousElementSibling;
      if (prev instanceof HTMLElement && prev.hasAttribute("data-listbox-header")) {
        const box = scroller.current;
        if (current === 0 && box && box.scrollHeight > box.clientHeight) {
          box.scrollTop = 0;
        } else {
          prev.scrollIntoView?.({ block: "nearest" });
        }
      }
      element.scrollIntoView?.({ block: "nearest" });
    };
    if (!isPageHidden(doc)) {
      reveal();
      return undefined;
    }
    let stopVisible: (() => void) | undefined;
    stopVisible = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      stopVisible?.();
      stopVisible = undefined;
      reveal();
    }, doc);
    return () => {
      stopVisible?.();
    };
  }, [activeId, current]);

  const last = items.length - 1;
  // `app.keyStyle` (Vim j/k/gg/G/l, Emacs Ctrl-N/P/A/E/F): the same moves as the arrows, Home,
  // End and Return. The rest (h, /, Esc, paging) is not this list's, so it goes on unchanged.
  const listKeys = useListKeys({
    onCommand: (command) => {
      const to: Partial<Record<ListCommand, number>> = {
        "list.next": Math.min(last, current + 1),
        "list.previous": Math.max(0, current - 1),
        "list.first": 0,
        "list.last": last,
      };
      if (command in to) {
        if (items.length) setCurrentHighlight(to[command]!);
        return;
      }
      if (command !== "list.open") return false;
      const item = items[current];
      if (item) onOpen(item);
    },
  });

  // The list's own window: the scroller's offset and height, and a Fenwick-tree height index
  // updated in O(k log N) per measured row without O(N) prefix-sum array rebuilds.
  const ownWindow = visibleWindow === undefined && items.length > LISTBOX_WINDOW_AFTER;
  const [view, setView] = useState({ top: 0, height: 0 });
  const [heightStore, setHeightStore] = useState<{
    ownWindow: boolean;
    items: readonly T[];
    getKey: (item: T) => string;
    index: ListboxHeightIndex<T>;
    revision: number;
  }>(() => ({
    ownWindow,
    items,
    getKey,
    index: new ListboxHeightIndex(ownWindow ? items : [], getKey),
    revision: 0,
  }));
  let activeHeightIndex = heightStore.index;
  if (heightStore.ownWindow !== ownWindow || heightStore.items !== items || heightStore.getKey !== getKey) {
    activeHeightIndex = heightStore.index.rebind(ownWindow ? items : [], getKey);
    setHeightStore({
      ownWindow,
      items,
      getKey,
      index: activeHeightIndex,
      revision: heightStore.revision + 1,
    });
  }
  // Latest window inputs synced after commit so scroll updates skip React re-renders
  // whenever the mounted segment range `[start, end, before]` is unchanged.
  const latestWindow = useRef<{
    index: ListboxHeightIndex<T>;
    current: number;
    segments: readonly ListboxSegment[];
  } | null>(null);
  const scrollFrame = useRef(0);
  const lastViewRef = useRef({ top: 0, height: 0 });
  const hiddenViewDirty = useRef(false);
  const hiddenRowDirty = useRef(false);
  const applyView = useCallback((top: number, height: number) => {
    lastViewRef.current = { top, height };
    setView((previous) => {
      if (previous.top === top && previous.height === height) return previous;
      const win = latestWindow.current;
      if (win && previous.height === height && height > 0) {
        const nextSegments = listboxSegmentsFromIndex(win.index, win.current, top, height);
        if (sameSegments(win.segments, nextSegments)) return previous;
      }
      return { top, height };
    });
  }, []);
  const readView = useCallback(() => {
    const node = scroller.current;
    if (!node) return;
    if (isPageHidden(node.ownerDocument)) {
      hiddenViewDirty.current = true;
      return;
    }
    hiddenViewDirty.current = false;
    applyView(node.scrollTop, node.clientHeight);
  }, [applyView]);
  const scheduleReadView = useCallback(() => {
    const node = scroller.current;
    if (node && isPageHidden(node.ownerDocument)) {
      hiddenViewDirty.current = true;
      return;
    }
    if (scrollFrame.current) return;
    const win = node?.ownerDocument.defaultView;
    if (win?.requestAnimationFrame) {
      scrollFrame.current = win.requestAnimationFrame(() => {
        scrollFrame.current = 0;
        readView();
      });
    } else {
      readView();
    }
  }, [readView]);
  // A mounted row that changes height on its own (an interface scale or text size change, a line
  // added to it) reads the heights again: one observer for the list, each row observed once.
  const [resized, setResized] = useState(0);
  useLayoutEffect(() => {
    if (!ownWindow) return;
    readView();
    const node = scroller.current;
    if (!node) return;
    let observing = false;
    const stopResize = observeElementResize(node, () => {
      if (isPageHidden(node.ownerDocument)) {
        hiddenViewDirty.current = true;
        return;
      }
      const height = node.clientHeight;
      if (height <= 0) return;
      const top = node.scrollTop;
      if (top === lastViewRef.current.top && height === lastViewRef.current.height) return;
      const commit = () => applyView(top, height);
      return observing ? () => flushSync(commit) : commit;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (scrollFrame.current) {
          node.ownerDocument.defaultView?.cancelAnimationFrame?.(scrollFrame.current);
          scrollFrame.current = 0;
          hiddenViewDirty.current = true;
        }
        return;
      }
      if (hiddenViewDirty.current) readView();
      if (hiddenRowDirty.current) {
        hiddenRowDirty.current = false;
        setResized((count) => count + 1);
      }
    }, node.ownerDocument);
    return () => {
      stopVisibility();
      stopResize();
      if (scrollFrame.current) {
        node.ownerDocument.defaultView?.cancelAnimationFrame?.(scrollFrame.current);
        scrollFrame.current = 0;
      }
    };
  }, [ownWindow, readView, applyView]);
  const rowObserver = useRef<
    | { onRowResize: (entry: ResizeObserverEntry | undefined) => void | (() => void); rows: Map<Element, () => void> }
    | undefined
  >(undefined);
  useLayoutEffect(() => {
    if (!ownWindow || typeof ResizeObserver === "undefined") return;
    let scheduled = false;
    const watch = {
      onRowResize: (entry: ResizeObserverEntry | undefined): (() => void) | undefined => {
        const listNode = scroller.current;
        if (isPageHidden(listNode?.ownerDocument)) {
          hiddenRowDirty.current = true;
          return;
        }
        if (listNode && listNode.clientHeight <= 0) return;
        if (entry?.contentRect && entry.contentRect.height <= 0 && entry.contentRect.width <= 0) return;
        if (scheduled) return;
        scheduled = true;
        return () => {
          scheduled = false;
          if (isPageHidden(scroller.current?.ownerDocument)) {
            hiddenRowDirty.current = true;
            return;
          }
          flushSync(() => setResized((count) => count + 1));
        };
      },
      rows: new Map<Element, () => void>(),
    };
    rowObserver.current = watch;
    return () => {
      for (const stop of watch.rows.values()) stop();
      watch.rows.clear();
      if (rowObserver.current === watch) rowObserver.current = undefined;
    };
  }, [ownWindow]);
  // When the mounted rows can change (the list, the scroll, the highlight, a row's size), read their
  // heights (only those, so it costs the window, not the list); a row whose height is new or changed
  // updates the map once. When every mounted row changed at once (two or more: an interface scale,
  // text size or look change), the heights measured before for the rows not mounted are dropped too,
  // so they take the mounted rows' mean and the list's length follows without visiting them.
  useLayoutEffect(() => {
    if (!ownWindow) return;
    const rows = scroller.current?.querySelectorAll<HTMLElement>(":scope > [role='option']") ?? [];
    const watch = rowObserver.current;
    if (watch) {
      for (const [row, stop] of watch.rows)
        if (!row.isConnected) {
          stop();
          watch.rows.delete(row);
        }
      for (const row of rows) {
        if (!watch.rows.has(row)) {
          watch.rows.set(row, observeElementResize(row, watch.onRowResize));
        }
        const prev = row.previousElementSibling;
        if (prev instanceof HTMLElement && prev.hasAttribute("data-listbox-header") && !watch.rows.has(prev)) {
          watch.rows.set(prev, observeElementResize(prev, watch.onRowResize));
        }
      }
    }
    if (isPageHidden(scroller.current?.ownerDocument)) {
      hiddenRowDirty.current = true;
      return;
    }
    let measured = 0;
    let changed = 0;
    const mounted: ListboxHeightUpdate[] = [];
    const updates: ListboxHeightUpdate[] = [];
    const seen = new Map<string, number>();
    for (const row of rows) {
      const index = Number(row.getAttribute("aria-posinset")) - 1;
      const item = items[index];
      const prev = row.previousElementSibling;
      const headerPx = prev instanceof HTMLElement && prev.hasAttribute("data-listbox-header") ? prev.offsetHeight : 0;
      const px = row.offsetHeight + headerPx;
      if (item === undefined || px <= 0) continue;
      const key = getKey(item);
      mounted.push({ index, key, height: px });
      const before = seen.get(key) ?? activeHeightIndex.getMeasured(key);
      if (before !== undefined) measured += 1;
      seen.set(key, px);
      if (before === px) continue;
      if (before !== undefined) changed += 1;
      updates.push({ index, key, height: px });
    }
    if (changed >= 2 && changed === measured && activeHeightIndex.measuredSize > seen.size) {
      activeHeightIndex.resetMeasured(mounted);
      setHeightStore((prev) => ({ ...prev, revision: prev.revision + 1 }));
    } else if (updates.length > 0 && activeHeightIndex.applyUpdates(updates)) {
      setHeightStore((prev) => ({ ...prev, revision: prev.revision + 1 }));
    }
  }, [ownWindow, items, getKey, renderGroupHeader, activeHeightIndex, view, current, resized]);
  const segments = ownWindow
    ? listboxSegmentsFromIndex(activeHeightIndex, current, view.top, view.height)
    : visibleWindow
      ? [{ start: visibleWindow.start, end: visibleWindow.end, before: visibleWindow.topSpace }]
      : [{ start: 0, end: items.length, before: 0 }];
  const after = ownWindow
    ? Math.max(0, activeHeightIndex.totalHeight - activeHeightIndex.offsetAt(segments.at(-1)?.end ?? 0))
    : (visibleWindow?.bottomSpace ?? 0);
  const windowed = ownWindow || visibleWindow !== undefined;
  // The rows' handlers are stable (a memoized row must not re-render for a new closure); they read
  // the list's latest state when they run.
  const latest = useRef({ current, items, onOpen, setCurrentHighlight });
  useLayoutEffect(() => {
    latest.current = { current, items, onOpen, setCurrentHighlight };
    latestWindow.current = ownWindow ? { index: activeHeightIndex, current, segments } : null;
  });
  const hoverRow = useCallback((index: number) => {
    if (index !== latest.current.current) {
      fromHover.current = true;
      latest.current.setCurrentHighlight(index);
    }
  }, []);
  const openRow = useCallback((index: number) => {
    const item = latest.current.items[index];
    if (item !== undefined) latest.current.onOpen(item);
  }, []);

  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    listKeys(event);
    if (event.defaultPrevented) return;
    // Cmd, Ctrl and Option chords are the app's.
    if (event.metaKey || event.altKey || event.ctrlKey) return;
    const moves: Record<string, number> = {
      ArrowDown: Math.min(last, current + 1),
      ArrowUp: Math.max(0, current - 1),
      Home: 0,
      End: last,
    };
    if (!event.shiftKey && event.key in moves) {
      event.preventDefault();
      setCurrentHighlight(moves[event.key]);
    } else if (!event.shiftKey && (event.key === "Enter" || event.key === " ")) {
      event.preventDefault();
      const item = items[current];
      if (item) onOpen(item);
    } else if (event.key.length === 1 && /\S/.test(event.key)) {
      const now = event.timeStamp;
      const joined = now - typed.current.at > TYPEAHEAD_RESET_MS ? event.key : typed.current.text + event.key;
      typed.current = { text: joined, at: now };
      // The same letter again cycles through the rows starting with it.
      const text = /^(.)\1*$/su.test(joined) ? event.key : joined;
      const wanted = text.toLocaleLowerCase();
      const order = items.map((_, index) => (current + (text.length === 1 ? 1 : 0) + index) % items.length);
      const match = order.find((index) => textValue(items[index]).toLocaleLowerCase().startsWith(wanted));
      if (match !== undefined) {
        event.preventDefault();
        setCurrentHighlight(match);
      }
    }
  };

  const list = (
    <div
      ref={attachList}
      id={listId}
      className={cx("ui-listbox ui-scroll-edge-fade", shellClassName !== undefined && "ui-popup-scroll", className)}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a native select cannot hold rich rows.
      role="listbox"
      // Controlled highlights belong to a field that keeps virtual focus (for example the
      // composer editor). Keep that list out of the Tab order; the field owns keyboard focus.
      tabIndex={activeIndex === undefined ? 0 : undefined}
      aria-label={label}
      aria-busy={ariaBusy || undefined}
      aria-activedescendant={activeId}
      onKeyDown={onKeyDown}
      onScroll={(event) => {
        if (ownWindow) scheduleReadView();
        onScroll?.(event);
      }}
    >
      {/* One flat keyed array: a row that moves between segments keeps its element. Rows, headers and
          spacers key apart ("row:", "header:", "spacer:"), so a caller's key never collides. */}
      {(() => {
        const rendered: ReactNode[] = [];
        for (let place = 0; place < segments.length; place += 1) {
          const segment = segments[place]!;
          if (segment.before > 0) {
            rendered.push(<div key={`spacer:${place}`} aria-hidden="true" style={{ height: segment.before }} />);
          }
          for (let index = segment.start; index < segment.end; index += 1) {
            const item = items[index]!;
            const itemKey = getKey(item);
            const header = renderGroupHeader?.(item, index);
            if (header != null && typeof header !== "boolean" && header !== "") {
              rendered.push(
                <div
                  key={`header:${itemKey}`}
                  data-listbox-header=""
                  aria-hidden="true"
                  onMouseDown={(event) => {
                    // Keep focus in a controlling input when the pointer lands on a non-interactive heading.
                    if (event.button === 0 && !event.ctrlKey) event.preventDefault();
                  }}
                >
                  {header}
                </div>,
              );
            }
            rendered.push(
              <ListboxRow
                key={`row:${itemKey}`}
                item={item}
                index={index}
                id={getItemId?.(item, index) ?? `${id}-${index}`}
                className={rowClassName}
                selected={index === current}
                setSize={windowed ? items.length : undefined}
                renderItem={renderItem}
                itemAttributes={itemAttributes}
                content={renderItem(item, index, index === current)}
                attributes={itemAttributes?.(item, index)}
                onHover={hoverRow}
                onOpen={openRow}
              />,
            );
          }
        }
        return rendered;
      })()}
      {after > 0 && <div aria-hidden="true" style={{ height: after }} />}
      {items.length === 0 && empty}
      {footer}
    </div>
  );
  if (shellClassName === undefined) return list;
  return (
    // A listbox shell is the live answer to what is typed in a field beside it (the composer's
    // slash, mention and emoji lists): its box follows the rows (ui/popupSettle.ts).
    <div ref={shellRef} className={cx(shellClassName, "ui-popup-scroll-shell")} data-popup-settle="results">
      {list}
    </div>
  );
}

interface ListboxRowProps {
  index: number;
  id: string;
  className?: string;
  selected: boolean;
  /** Set when the list is windowed: the full length, for aria-setsize and aria-posinset. */
  setSize?: number;
  /** The row's item and the callbacks that drew it: unchanged, the row is (a stable callback's
   * output may hold a new handler or style object each call, which no comparison would match). */
  item: unknown;
  renderItem: unknown;
  itemAttributes: unknown;
  /** What the row draws, and its attributes: else compared by value, so a new callback identity
   * alone (a caller's inline arrow) re-renders nothing. */
  content: ReactNode;
  attributes?: Record<string, string | undefined>;
  onHover(index: number): void;
  onOpen(index: number): void;
}

/** The row props compared together, by the item and its callbacks or else by what they draw. */
const DRAWN_BY: ReadonlySet<keyof ListboxRowProps> = new Set([
  "item",
  "renderItem",
  "itemAttributes",
  "content",
  "attributes",
]);

const ListboxRow = memo(
  function ListboxRow({
    index,
    id,
    className,
    selected,
    setSize,
    item,
    renderItem,
    content,
    attributes,
    onHover,
    onOpen,
  }: ListboxRowProps) {
    return (
      <div
        id={id}
        className={cx("ui-listbox-row", className)}
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- rows of the listbox above.
        role="option"
        tabIndex={-1}
        aria-selected={selected}
        aria-posinset={setSize === undefined ? undefined : index + 1}
        aria-setsize={setSize}
        {...attributes}
        onMouseMove={() => onHover(index)}
        onMouseDown={(event) => {
          // Secondary/middle press and macOS Control-click keep the system context menu.
          if (event.button !== 0 || event.ctrlKey) return;
          event.preventDefault();
          onOpen(index);
        }}
      >
        <ListboxRowContent item={item} renderItem={renderItem} selected={selected} content={content} />
      </div>
    );
  },
  (previous, next) => {
    for (const key in next) {
      if (!Object.hasOwn(next, key)) continue;
      const propKey = key as keyof ListboxRowProps;
      if (DRAWN_BY.has(propKey)) continue;
      if (!Object.is(previous[propKey], next[propKey])) return false;
    }
    const sameItem = Object.is(previous.item, next.item);
    return (
      ((sameItem && Object.is(previous.itemAttributes, next.itemAttributes)) ||
        sameAttributes(previous.attributes, next.attributes)) &&
      ((sameItem && Object.is(previous.renderItem, next.renderItem)) || sameDrawn(previous.content, next.content))
    );
  },
);

/** The row's content on its own: a highlight change re-renders the row, and its content only when
 * what it draws changed (renderItem takes `selected`, so the same item and callback count as the same
 * content only at the same highlight). */
const ListboxRowContent = memo(
  function ListboxRowContent({
    content,
  }: {
    item: unknown;
    renderItem: unknown;
    selected: boolean;
    content: ReactNode;
  }) {
    return content;
  },
  (previous, next) =>
    (Object.is(previous.item, next.item) &&
      Object.is(previous.renderItem, next.renderItem) &&
      previous.selected === next.selected) ||
    sameDrawn(previous.content, next.content),
);

function sameAttributes(
  a: Record<string, string | undefined> | undefined,
  b: Record<string, string | undefined> | undefined,
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  let countA = 0;
  for (const key in a) {
    if (!Object.hasOwn(a, key)) continue;
    countA += 1;
    if (!Object.hasOwn(b, key) || a[key] !== b[key]) return false;
  }
  let countB = 0;
  for (const key in b) {
    if (Object.hasOwn(b, key)) countB += 1;
  }
  return countA === countB;
}
