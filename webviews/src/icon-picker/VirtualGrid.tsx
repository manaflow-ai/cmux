// A virtualized grid: only the rows in the viewport (plus overscan) mount, absolutely positioned
// by their precomputed top. Scrolling re-renders only when the first visible row changes, and the
// row keys are stable, so React keeps the DOM of rows that stay on screen. The viewport is a tiny
// external store driven by the scroll and resize events (no effects).
import { observeElementResize } from "../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import { useSyncExternalStore, type CSSProperties, type ReactNode } from "react";
import { flushSync } from "react-dom";
import { rowAt, scrollToReveal, visibleRows, type GridLayout } from "./gridModel";

export class GridViewport {
  private element: HTMLElement | null = null;
  private stopResize?: () => void;
  private stopVisibility?: () => void;
  private pendingMeasure = false;
  private pendingScroll = false;
  private pendingReveal: { layout: GridLayout<unknown> | (() => GridLayout<unknown>); item: number } | undefined;
  private state = { row: 0, height: 0, top: 0 };
  private lastWidth = -1;
  private observing = false;
  private readonly listeners = new Set<() => void>();
  /** Called with the usable width when it changes (the store derives columns from it). */
  onWidth?: (width: number) => void;
  /** Optional resolver returning the latest layout after `onWidth` rebuilds columns. */
  getLayout?: () => GridLayout<unknown>;

  constructor(private readonly cell: number) {}

  readonly subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  readonly getSnapshot = () => this.state;

  /** Callback ref for the scroll container. */
  readonly attach = (element: HTMLElement | null) => {
    if (this.element === element) return;
    this.element?.removeEventListener("scroll", this.onScroll);
    this.stopResize?.();
    this.stopResize = undefined;
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.pendingMeasure = false;
    this.pendingScroll = false;
    this.pendingReveal = undefined;
    this.element = element;
    if (!element) return;
    element.addEventListener("scroll", this.onScroll, { passive: true });
    this.observing = false;
    this.stopResize = observeElementResize(element, () => this.measureOnResize());
    this.observing = true;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      if (this.pendingMeasure) {
        this.pendingMeasure = false;
        // Commit the updated layout height before any deferred reveal sets scrollTop, so the
        // browser does not clamp scrollTop against the pre-resize .icon-grid-body height.
        if (this.observing && this.listeners.size > 0) flushSync(() => this.measure());
        else this.measure();
      }
      if (this.pendingReveal) {
        const next = this.pendingReveal;
        this.pendingReveal = undefined;
        const resolved = typeof next.layout === "function" ? next.layout() : (this.getLayout?.() ?? next.layout);
        this.reveal(resolved, next.item);
        this.pendingScroll = false;
        this.onScroll();
      } else if (this.pendingScroll) {
        this.pendingScroll = false;
        this.onScroll();
      }
    }, element.ownerDocument);
    this.measure();
  };

  /** Scrolls so `item` is fully visible (keyboard moves). */
  reveal<T>(layout: GridLayout<T> | (() => GridLayout<T>), item: number) {
    if (!this.element || item < 0) return;
    if (isPageHidden(this.element.ownerDocument)) {
      this.pendingReveal = { layout: layout as GridLayout<unknown> | (() => GridLayout<unknown>), item };
      return;
    }
    this.pendingReveal = undefined;
    const current = typeof layout === "function" ? layout() : layout;
    const top = scrollToReveal(current, item, this.element.scrollTop, this.element.clientHeight);
    if (top !== null) this.element.scrollTop = top;
  }

  scrollToTop() {
    this.scrollTo(0);
  }

  /** Scrolls to offset `top` (a category jump to its section header). */
  scrollTo(top: number) {
    this.pendingReveal = undefined;
    if (this.element) this.element.scrollTop = top;
    this.onScroll();
  }

  private measure() {
    if (!this.element) return;
    if (isPageHidden(this.element.ownerDocument)) {
      this.pendingMeasure = true;
      return;
    }
    this.pendingMeasure = false;
    const width = this.element.clientWidth;
    const height = this.element.clientHeight;
    if (width <= 0 || height <= 0) return;
    this.lastWidth = width;
    this.onWidth?.(width);
    this.publish({ row: this.state.row, height, top: this.element.scrollTop });
  }

  private measureOnResize(): (() => void) | undefined {
    if (!this.element) return undefined;
    if (isPageHidden(this.element.ownerDocument)) {
      this.pendingMeasure = true;
      return undefined;
    }
    this.pendingMeasure = false;
    const width = this.element.clientWidth;
    const height = this.element.clientHeight;
    if (width <= 0 || height <= 0) return undefined;
    const top = this.element.scrollTop;
    const widthChanged = width !== this.lastWidth;
    const heightChanged = height !== this.state.height;
    if (!widthChanged && !heightChanged) return undefined;
    return () => {
      const commit = () => {
        if (widthChanged) {
          this.lastWidth = width;
          this.onWidth?.(width);
        }
        this.publish({ row: this.state.row, height, top });
      };
      if (this.observing && this.listeners.size > 0) flushSync(commit);
      else commit();
    };
  }

  private readonly onScroll = () => {
    if (!this.element) return;
    if (isPageHidden(this.element.ownerDocument)) {
      this.pendingScroll = true;
      return;
    }
    this.pendingScroll = false;
    const top = this.element.scrollTop;
    // 4 px buckets: the window and the docked header follow the scroll closely, and a frame
    // that scrolls less than 4 px renders nothing.
    this.publish({ row: Math.floor(top / 4), height: this.element.clientHeight, top });
  };

  /** Publishes only when the first visible row or the height changes (the window's inputs). */
  private publish(next: { row: number; height: number; top: number }) {
    if (next.row === this.state.row && next.height === this.state.height) return;
    this.state = next;
    for (const listener of this.listeners) listener();
  }
}

export function VirtualGrid<T>({
  layout,
  viewport,
  containerRef,
  active,
  id,
  label,
  renderCell,
  onPick,
  onHover,
  empty,
}: {
  layout: GridLayout<T>;
  viewport: GridViewport;
  /** `viewport.attach`, passed apart so the compiler does not treat the viewport as a ref. */
  containerRef: (element: HTMLElement | null) => void;
  active: number;
  id: string;
  label: string;
  renderCell: (item: T) => ReactNode;
  onPick: (index: number) => void;
  onHover: (index: number) => void;
  empty: ReactNode;
}) {
  const view = useSyncExternalStore(viewport.subscribe, viewport.getSnapshot);
  // `top` is at most one row stale (it updates when the first row changes); overscan covers it.
  const { start, end } = visibleRows(layout, view.top, Math.max(view.height, layout.metrics.cell * 12));
  const rows = layout.rows.slice(start, end);
  const docked = dockedHeader(layout, view.top);
  const tile = { "--icon-cell": `${layout.metrics.cell}px`, "--icon-header": `${layout.metrics.header}px` };
  return (
    <div className="icon-grid-frame" style={tile as CSSProperties} data-docked={docked ? "" : undefined}>
      {docked && (
        <div className="icon-grid-docked" aria-hidden>
          <span>{docked.title}</span>
          <span className="icon-grid-count">{docked.count}</span>
        </div>
      )}
      <div className="icon-grid-scroll" ref={containerRef} aria-label={label} id={id}>
        {layout.items.length === 0 ? (
          <div className="icon-grid-empty">{empty}</div>
        ) : (
          <div className="icon-grid-body" style={{ height: layout.height }}>
            {/* visible-only-ok: `rows` is the grid's windowed rows (only those near the viewport), not every icon. */}
            {rows.map((row) =>
              row.kind === "header" ? (
                <div key={row.key} className="icon-grid-header" style={{ transform: `translateY(${row.top}px)` }}>
                  <span>{row.title}</span>
                  <span className="icon-grid-count">{row.count}</span>
                </div>
              ) : (
                <div key={row.key} className="icon-grid-row" style={{ transform: `translateY(${row.top}px)` }}>
                  {/* visible-only-ok: one grid row's icons, bounded by the column count. */}
                  {row.items.map((item, offset) => {
                    const index = row.first + offset;
                    return (
                      // A button outside the tab order: focus stays in the search field, which
                      // names the active cell with aria-activedescendant.
                      <button
                        key={index}
                        type="button"
                        tabIndex={-1}
                        id={`${id}-cell-${index}`}
                        className="icon-cell"
                        aria-pressed={index === active}
                        data-active={index === active || undefined}
                        onMouseDown={(event) => event.preventDefault()}
                        onMouseEnter={() => onHover(index)}
                        onClick={() => onPick(index)}
                      >
                        {renderCell(item)}
                      </button>
                    );
                  })}
                </div>
              ),
            )}
          </div>
        )}
      </div>
    </div>
  );
}

/** The header of the section at the top of the viewport (the docked header), or null. */
export function dockedHeader<T>(layout: GridLayout<T>, top: number): { title: string; count: number } | null {
  if (top <= 0) return null; // the section's own header is in place
  for (let index = rowAt(layout, top); index >= 0; index--) {
    const row = layout.rows[index];
    if (row.kind === "header") return { title: row.title, count: row.count };
  }
  return null;
}
