// Tables in the markdown editor, as Obsidian's (MARKDOWN-OBSIDIAN-PARITY, PARITY.md):
//
// - Keys: Return goes to the cell below and adds a row under the last one, Tab past the last cell
//   adds a row, Cmd-A selects the cell's text and then the whole table, Escape drops a cell
//   selection to a caret.
// - Copying a cell selection writes a Markdown table (text/plain) and an HTML table (text/html, for
//   spreadsheets).
// - A click places the caret; a drag and a Shift-click select text, also across cells, as in Safari
//   and the rest of the document (user 2026-10-28: snapping to whole cells was "extremely
//   unintuitive"). Whole cells are selected by Cmd-A, and Shift-click extends such a selection.
// - A drag that starts in a cell and leaves the table selects text from the press to the pointer
//   (MARKDOWN-SELECTION). prosemirror-tables kept a one-cell selection for the rest of such a drag:
//   it holds the selection while its drag runs and finds no cell under the pointer.
// - Column widths: a handle on each column's right edge; a drag sets the width, a double-click fits
//   the column to its content. Widths are a view setting kept per file (`TableWidths`), never
//   written to the file: GFM has no column widths, and a resize must not mark the file edited.
import type { Node as ProseNode, ResolvedPos, Schema } from "@milkdown/kit/prose/model";
import { AllSelection, Plugin, TextSelection, type EditorState, type Selection } from "@milkdown/kit/prose/state";
import {
  CellSelection,
  TableMap,
  TableView,
  addColumnAfter,
  addColumnBefore,
  deleteColumn,
  deleteRow,
  deleteTable,
  findTable,
  goToNextCell,
  isInTable,
  selectedRect,
  tableEditingKey,
} from "@milkdown/kit/prose/tables";
import type { EditorView, ViewMutationRecord } from "@milkdown/kit/prose/view";
import { $prose } from "@milkdown/kit/utils";
import {
  followShownScrollerFade,
  MORE_LEFT_ATTRIBUTE,
  MORE_RIGHT_ATTRIBUTE,
  RESIZE_HANDLE_ATTRIBUTE,
  SIDEWAYS_ATTRIBUTE,
  SIDEWAYS_INK,
  SIDEWAYS_SCROLLER_ATTRIBUTE,
  sidewaysEdges,
} from "../../scrollers";
import { watchPress } from "../../ui/pressRelease";
import { observeElementsResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/**
 * Column widths, in CSS pixels, for each table of the open file. A table is known by its index in
 * the file and the key of its header row (`headerKey`): an edit elsewhere keeps its widths, a table
 * added above it moves its widths with it, and a changed header drops them
 * (plans/cmux-next/MARKDOWN-TABLE-WIDTHS-DESIGN.md).
 */
export interface TableWidths {
  /** The saved widths of table `index` with header `header`, one per column, or null. */
  get(index: number, header: string): number[] | null;
  /**
   * Saves (or with null forgets) the widths of table `index`. `live` is every table's header key
   * in the file now, in order: a saved table no longer among them is dropped in the same write.
   */
  set(index: number, header: string, widths: number[] | null, live: readonly string[]): void;
  /** Forgets the widths of every table of the open file. */
  clear(): void;
  /** Calls `listener` after `clear` (each table view lays itself out again); returns the unsubscribe. */
  subscribe(listener: () => void): () => void;
}

/** One saved table: index `i`, header key `h`, widths `w`. */
export interface SavedTable {
  i: number;
  h: string;
  w: number[];
}

/** The value a file's widths are kept as (the host stores it as is: `cmux.markdown.setTableWidths`). */
export interface SavedTableWidths {
  v: 1;
  tables: SavedTable[];
}

/** The most tables and columns one file keeps (the host refuses more than 256 of either). */
const MAX_TABLES = 128;
const MAX_COLUMNS = 128;

/** A short key of a table's header row: its cell texts (FNV-1a, 32 bits, hex) and column count. */
export function headerKey(cells: readonly string[]): string {
  let hash = 0x811c9dc5 | 0;
  for (let c = 0; c < cells.length; c += 1) {
    if (c > 0) hash = Math.imul(hash ^ 0x1f, 0x01000193);
    const cell = cells[c]!;
    const len = cell.length;
    for (let i = 0; i < len; i += 1) {
      let cp = cell.charCodeAt(i);
      if (cp >= 0xd800 && cp <= 0xdbff && i + 1 < len) {
        const low = cell.charCodeAt(i + 1);
        if (low >= 0xdc00 && low <= 0xdfff) {
          cp = ((cp - 0xd800) << 10) + (low - 0xdc00) + 0x10000;
          i += 1;
        }
      }
      hash = Math.imul(hash ^ cp, 0x01000193);
    }
  }
  return `${cells.length}-${(hash >>> 0).toString(16).padStart(8, "0")}`;
}

/** The saved tables in `value`, or [] when it is not a `SavedTableWidths`. */
export function parseSavedTableWidths(value: unknown): SavedTable[] {
  const tables = (value as Partial<SavedTableWidths> | null)?.tables;
  if ((value as Partial<SavedTableWidths> | null)?.v !== 1 || !Array.isArray(tables)) return [];
  return tables.filter(
    (table): table is SavedTable =>
      Number.isInteger(table?.i) &&
      table.i >= 0 &&
      typeof table.h === "string" &&
      Array.isArray(table.w) &&
      table.w.length > 0 &&
      table.w.every((width: unknown) => typeof width === "number" && width > 0),
  );
}

/** Where a file's tables are loaded from and saved to. `save(path, null)` forgets the file. */
export interface TableWidthBackend {
  load(path: string): SavedTable[];
  save(path: string, value: SavedTableWidths | null): void;
}

/**
 * `TableWidths` over a backend, for the file `path()` names (read on each call: link navigation
 * changes the file). Each file's tables are loaded once and kept; each `set` or `clear` is one
 * backend save, so a column drag (one `set` when it ends) is one write.
 */
export function tableWidthsOver(path: () => string | undefined, backend: TableWidthBackend): TableWidths {
  const files = new Map<string, SavedTable[]>();
  const listeners = new Set<() => void>();
  const tables = (file: string) => {
    let saved = files.get(file);
    if (!saved) files.set(file, (saved = backend.load(file)));
    return saved;
  };
  const save = (file: string, saved: SavedTable[]) => {
    files.set(file, saved);
    backend.save(file, saved.length ? { v: 1, tables: saved } : null);
  };
  return {
    get(index, header) {
      const file = path();
      if (!file) return null;
      const saved = tables(file);
      let moved: number[] | null = null;
      let movedCount = 0;
      for (let i = 0; i < saved.length; i += 1) {
        const table = saved[i]!;
        if (table.h !== header) continue;
        if (table.i === index) return table.w;
        moved = table.w;
        movedCount += 1;
      }
      // A table added or removed above moves the others: the one saved table with this header.
      return movedCount === 1 ? moved : null;
    },
    set(index, header, widths, live) {
      const file = path();
      if (!file) return;
      // Each saved table stays where its header is now (moved when it is the one table with that
      // header), and a header no table has any more is dropped.
      const saved = tables(file);
      let uniqueLive: Map<string, number> | undefined;
      const kept: SavedTable[] = [];
      const usedIndices = new Set<number>();
      for (let s = 0; s < saved.length; s += 1) {
        const table = saved[s]!;
        let at = table.i;
        if (live[at] !== table.h) {
          if (!uniqueLive) {
            uniqueLive = new Map();
            for (let i = 0; i < live.length; i += 1) {
              const h = live[i]!;
              uniqueLive.set(h, uniqueLive.has(h) ? -1 : i);
            }
          }
          at = uniqueLive.get(table.h) ?? -1;
        }
        if (at >= 0 && at !== index && !usedIndices.has(at)) {
          usedIndices.add(at);
          kept.push({ ...table, i: at });
        }
      }
      if (widths) {
        const limit = Math.min(widths.length, MAX_COLUMNS);
        const rounded: number[] = [];
        for (let c = 0; c < limit; c += 1) rounded.push(Math.round(widths[c]!));
        kept.push({ i: index, h: header, w: rounded });
      }
      kept.sort((a, b) => a.i - b.i);
      save(file, kept.length > MAX_TABLES ? kept.slice(0, MAX_TABLES) : kept);
    },
    clear() {
      const file = path();
      if (!file) return;
      save(file, []);
      for (const listener of listeners) listener();
    },
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
}

/** The storage the page-only fallback keeps widths in (localStorage; a stand-in in tests). */
export interface WidthStorage {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

function localStore(): WidthStorage | null {
  try {
    return globalThis.localStorage ?? null;
  } catch {
    return null;
  }
}

/** Page-storage fallback widths per file path (the app persists them on the file via `hostTableWidths`). */
export function storedTableWidths(
  path: () => string | undefined,
  storage: WidthStorage | null = localStore(),
): TableWidths {
  const key = (file: string) => `cmux.markdown.columnWidths:${file}`;
  return tableWidthsOver(path, {
    load(file) {
      try {
        return parseSavedTableWidths(JSON.parse(storage?.getItem(key(file)) ?? "null"));
      } catch {
        return [];
      }
    },
    save(file, value) {
      if (!storage) return;
      const k = key(file);
      try {
        if (value) {
          const raw = JSON.stringify(value);
          if (storage.getItem(k) !== raw) storage.setItem(k, raw);
        } else if (storage.getItem(k) !== null) storage.removeItem(k);
      } catch {}
    },
  });
}

/**
 * Widths the host keeps with the file (its extended attribute, then an app-side copy): `initial`
 * answers what the host sent for a file in its config (`tableWidths`), `write` sends one
 * `cmux.markdown.setTableWidths` per change.
 */
export function hostTableWidths(
  path: () => string | undefined,
  initial: (path: string) => unknown,
  write: (path: string, value: SavedTableWidths | null) => void,
): TableWidths {
  return tableWidthsOver(path, { load: (file) => parseSavedTableWidths(initial(file)), save: write });
}

/** Each table view by its `.tableWrapper` (the right-click's Reset Column Widths finds its table). */
const viewsByWrapper = new WeakMap<Element, ResizableTableView>();

/** The table view around `target`, or null. */
export function tableViewAt(target: Element | null): ResizableTableView | null {
  const wrapper = target?.closest?.(".tableWrapper");
  return wrapper ? (viewsByWrapper.get(wrapper) ?? null) : null;
}

/**
 * Each document's table positions, in order (`ResizableTableView.index`), from each top-level
 * block's (offsets in it). Every table view asks, at its mount and on each edit in it: a walk of the
 * document each time made a file of many tables quadratic to open and a keystroke in a cell walk
 * every node. ProseMirror keeps the blocks an edit did not touch, so only the new ones are walked.
 */
const tablesByDoc = new WeakMap<ProseNode, readonly number[]>();
const tablesByBlock = new WeakMap<ProseNode, readonly number[]>();

function tableStarts(doc: ProseNode): readonly number[] {
  const cached = tablesByDoc.get(doc);
  if (cached) return cached;
  const starts: number[] = [];
  doc.forEach((block, offset) => {
    let inBlock = tablesByBlock.get(block);
    if (!inBlock) {
      const found: number[] = [];
      if (block.type.name === "table") found.push(0);
      // A paragraph or heading holds no table: its text is not walked.
      else if (!block.isTextblock)
        block.descendants((node, at) => {
          if (node.type.name !== "table") return !node.isTextblock;
          found.push(at + 1);
          return false;
        });
      tablesByBlock.set(block, (inBlock = found));
    }
    for (const at of inBlock) starts.push(offset + at);
  });
  tablesByDoc.set(doc, starts);
  return starts;
}

/** The narrowest a column can be dragged to, in CSS pixels. */
export const MIN_COLUMN_WIDTH = 40;

/**
 * How close to a column boundary, in pixels either side, the pointer shows that column's line. The
 * handle (the element that carries `cursor: col-resize` and takes the press) covers exactly this
 * zone, so the line, the cursor and the drag always agree (user 2026-10-20: the line showed while
 * the cursor stayed a text cursor).
 */
const EDGE = 5;

/**
 * prosemirror-tables' TableView (the `.tableWrapper` a wide table scrolls sideways in) with
 * column resize handles. Widths come from `TableWidths`, not the document: `colwidth` attrs would
 * be a document change, and GFM cannot write them.
 */
export class ResizableTableView extends TableView {
  private readonly handle: HTMLElement;
  private column = -1;
  private dragging = false;
  // A column drag's watch (pressRelease.ts): a table gone mid-drag leaves no listener behind.
  private stopDrag: (() => void) | undefined;

  constructor(
    node: ProseNode,
    private readonly view: EditorView,
    private readonly getPos: () => number | undefined,
    private readonly widths: TableWidths | undefined,
    cellMinWidth = 100,
  ) {
    super(node, cellMinWidth);
    // A wide table shows that it scrolls by the thin sideways scrollbar, drawn at rest too
    // (scrollers.ts), and by a short fade on each edge with more table past it (styles.css,
    // user 2026-11-07: "markdown missing fade now"). Set before the box is in the page: WebKit
    // picks a scroller's kind when it makes it.
    this.dom.setAttribute(SIDEWAYS_SCROLLER_ATTRIBUTE, "");
    this.handle = document.createElement("div");
    this.handle.className = "md-col-resize";
    this.handle.setAttribute(RESIZE_HANDLE_ATTRIBUTE, "");
    this.handle.contentEditable = "false";
    this.handle.hidden = true;
    this.handle.setAttribute("aria-hidden", "true");
    this.dom.append(this.handle);
    this.dom.addEventListener("mousemove", this.hover, { passive: true });
    this.dom.addEventListener("mouseleave", this.leave);
    this.handle.addEventListener("mousedown", this.startDrag);
    this.handle.addEventListener("dblclick", this.fit);
    this.dom.addEventListener("scroll", this.layoutChanged, { passive: true });
    this.dom.addEventListener("wheel", this.shiftWheel, { passive: false });
    // The box and the table change size with the pane, the text width, an edit and a column drag.
    this.stopResize = observeElementsResize([this.dom, this.table], this.onResize);
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (this.destroyed || hidden || !this.pendingLayout) return;
      this.pendingLayout = false;
      this.prepareLayoutChanged(false)?.();
    }, this.dom.ownerDocument);
    this.unsubscribe = widths?.subscribe(() => this.applySaved()) ?? (() => {});
    // Its thin thumb fades in and out under the scrollbar fade (scrollers.ts SIDEWAYS_INK).
    this.unfade = followShownScrollerFade(this.dom, SIDEWAYS_INK);
    viewsByWrapper.set(this.dom, this);
    this.applySaved();
  }

  private readonly unsubscribe: () => void;
  private readonly unfade: () => void;

  private readonly stopResize: () => void;
  private readonly stopVisibility: () => void;
  private pendingLayout = false;
  private destroyed = false;
  /** Where the pointer last was over the table's box (client coordinates); null once it left. */
  private pointer: { x: number; y: number } | null = null;
  /** Last applied handle styles so 120Hz hover over the same boundary skips redundant style writes. */
  private lastHandle: { left: number; width: number; line: number; top: number; height: number } | null = null;

  /**
   * A scroll or a size change moved the boundaries under a still pointer: the line follows the
   * pointer (shown only if it is on a boundary now), never stays where the pointer no longer is.
   */
  private prepareLayoutChanged(fromObserver: boolean): (() => void) | undefined {
    if (this.destroyed) return undefined;
    const box = this.dom;
    if (isPageHidden(box.ownerDocument)) {
      this.pendingLayout = true;
      return undefined;
    }
    const scrollLeft = box.scrollLeft;
    const clientWidth = box.clientWidth;
    const scrollWidth = box.scrollWidth;
    // Ignore hidden-tab 0-width collapse during ResizeObserver callbacks so edge fades and
    // sideways-scroll state stay intact across tab switches.
    if (fromObserver && clientWidth <= 0 && box.getBoundingClientRect().width <= 0) return undefined;
    const edges = sidewaysEdges({ scrollLeft, clientWidth, scrollWidth });
    const sideways = clientWidth < scrollWidth - 0.5;
    const shouldRefresh = !this.dragging;
    let handlePlan:
      | { column: number; left: number; width: number; line: number; top: number; height: number }
      | null
      | undefined;
    if (shouldRefresh && this.pointer) {
      const tableRect = this.table.getBoundingClientRect();
      if (this.pointer.y >= tableRect.top && this.pointer.y < tableRect.bottom) {
        const boxRect = box.getBoundingClientRect();
        const hit = this.hit(this.pointer.x, boxRect, tableRect);
        handlePlan = hit ? this.planHandlePlace(hit, boxRect, tableRect) : null;
      } else {
        handlePlan = null;
      }
    }
    return () => {
      if (this.destroyed) return;
      if (box.hasAttribute(MORE_LEFT_ATTRIBUTE) !== edges.left) box.toggleAttribute(MORE_LEFT_ATTRIBUTE, edges.left);
      if (box.hasAttribute(MORE_RIGHT_ATTRIBUTE) !== edges.right)
        box.toggleAttribute(MORE_RIGHT_ATTRIBUTE, edges.right);
      if (box.hasAttribute(SIDEWAYS_ATTRIBUTE) !== sideways) box.toggleAttribute(SIDEWAYS_ATTRIBUTE, sideways);
      if (shouldRefresh) {
        if (!this.pointer || !handlePlan) this.hide();
        else this.applyHandlePlace(handlePlan);
      }
    };
  }

  private readonly layoutChanged = (): void => {
    this.prepareLayoutChanged(false)?.();
  };

  private readonly onResize = (): (() => void) | undefined => this.prepareLayoutChanged(true);

  private readonly leave = (): void => {
    this.pointer = null;
    if (!this.dragging) this.hide();
  };

  /**
   * Shift and a vertical wheel scroll a wide table sideways. macOS turns a mouse's Shift-wheel into
   * a horizontal one before the page sees it, but not every engine or device does (WebKit keeps
   * it vertical when the event arrives as deltaY), and then the page scrolled down instead.
   */
  private readonly shiftWheel = (event: WheelEvent): void => {
    if (!event.shiftKey || event.deltaX !== 0 || event.deltaY === 0 || event.ctrlKey || event.metaKey) return;
    const box = this.dom;
    const max = box.scrollWidth - box.clientWidth;
    if (max <= 1) return;
    const step =
      event.deltaMode === WheelEvent.DOM_DELTA_LINE
        ? 16
        : event.deltaMode === WheelEvent.DOM_DELTA_PAGE
          ? box.clientWidth
          : 1;
    event.preventDefault();
    box.scrollLeft = Math.max(0, Math.min(max, box.scrollLeft + event.deltaY * step));
  };

  override update(node: ProseNode): boolean {
    if (!super.update(node)) return false;
    this.applySaved();
    return true;
  }

  /** The header key (`headerKey`) of every table of the document, in order. */
  private liveHeaders(): string[] {
    const headers: string[] = [];
    this.view.state.doc.descendants((node) => {
      if (node.type.name !== "table") return true;
      headers.push(tableHeaderKey(node));
      return false;
    });
    return headers;
  }

  /** Saves (null: forgets) this table's widths: one write, at the end of a drag or a fit. */
  private save(widths: number[] | null): void {
    this.widths?.set(this.index(), tableHeaderKey(this.node), widths, this.liveHeaders());
  }

  /** Forgets this table's widths and lays it out at its natural widths (Reset Column Widths). */
  resetWidths(): void {
    this.layout(null);
    this.save(null);
  }

  /** The table's index among the document's tables (its key in `TableWidths`). */
  private index(): number {
    const pos = this.getPos();
    if (pos === undefined) return -1;
    // The tables that start before it (a binary search: each of a file's tables asks).
    const starts = tableStarts(this.view.state.doc);
    let index = 0;
    for (let end = starts.length; index < end;) {
      const middle = (index + end) >> 1;
      if (starts[middle]! < pos) index = middle + 1;
      else end = middle;
    }
    return index;
  }

  private columns(): HTMLTableColElement[] {
    return [...this.colgroup.children] as HTMLTableColElement[];
  }

  private applySaved(): void {
    if (!this.widths || this.view.isDestroyed) return;
    const saved = this.widths.get(this.index(), tableHeaderKey(this.node));
    this.layout(saved && saved.length === this.columns().length ? saved : null);
  }

  /** Fixed widths for every column, or null for the natural (auto) layout. */
  private layout(widths: number[] | null): void {
    const columns = this.colgroup.children;
    if (!widths) {
      for (let i = 0; i < columns.length; i += 1) (columns[i] as HTMLTableColElement).style.width = "";
      this.table.style.tableLayout = "";
      this.table.style.width = "";
      this.table.style.minWidth = `${columns.length * this.defaultCellMinWidth}px`;
      return;
    }
    let totalWidth = 0;
    for (let i = 0; i < widths.length; i += 1) {
      const width = widths[i]!;
      totalWidth += width;
      const column = columns[i] as HTMLTableColElement | undefined;
      if (column) column.style.width = `${width}px`;
    }
    this.table.style.tableLayout = "fixed";
    this.table.style.width = `${totalWidth}px`;
    this.table.style.minWidth = "";
  }

  /** Each column's drawn width now (the first row's cells; GFM tables have no spans). */
  private measured(): number[] {
    const row = this.table.querySelector("tr");
    if (!row) return [];
    const cells = row.children;
    const out: number[] = [];
    for (let i = 0; i < cells.length; i += 1) out.push(cells[i]!.getBoundingClientRect().width);
    return out;
  }

  private readonly hover = (event: MouseEvent): void => {
    this.pointer = { x: event.clientX, y: event.clientY };
    if (!this.dragging) this.refresh();
  };

  /** Shows the line of the boundary under the pointer, or hides it. */
  private refresh(): void {
    if (!this.pointer) {
      this.hide();
      return;
    }
    const table = this.table.getBoundingClientRect();
    if (this.pointer.y < table.top || this.pointer.y >= table.bottom) {
      this.hide();
      return;
    }
    const box = this.dom.getBoundingClientRect();
    const hit = this.hit(this.pointer.x, box, table);
    if (hit) this.place(hit, box, table);
    else this.hide();
  }

  /**
   * The zone of each column's right boundary in client x: `EDGE` either side of the line, kept
   * inside the box's visible width and the table's right edge (the last column's handle never
   * sticks out of the scroll box). The one hit test and the one handle geometry use it.
   */
  private zones(box: DOMRect, table: DOMRect): Array<{ column: number; line: number; start: number; end: number }> {
    const row = this.table.querySelector("tr");
    if (!row) return [];
    const visibleStart = box.left + this.dom.clientLeft;
    const visibleEnd = visibleStart + (this.dom.clientWidth || box.width);
    const tableEnd = table.right;
    const cells = row.children;
    const result: Array<{ column: number; line: number; start: number; end: number }> = [];
    for (let column = 0; column < cells.length; column++) {
      const line = cells[column]!.getBoundingClientRect().right;
      const start = Math.max(line - EDGE, visibleStart);
      const end = Math.min(line + EDGE, visibleEnd, tableEnd);
      result.push({ column, line, start, end });
    }
    return result;
  }

  /** The zone the point is in (the nearest boundary when two overlap), within the table's height. */
  private hit(
    x: number,
    box: DOMRect,
    table: DOMRect,
  ): { column: number; line: number; start: number; end: number } | null {
    let best: { column: number; line: number; start: number; end: number } | null = null;
    for (const zone of this.zones(box, table)) {
      if (x < zone.start || x >= zone.end || zone.end <= zone.start) continue;
      if (!best || Math.abs(x - zone.line) < Math.abs(x - best.line)) best = zone;
    }
    return best;
  }

  /** Shows the handle over exactly `zone`, its line on the boundary. */
  private planHandlePlace(
    zone: { column: number; line: number; start: number; end: number },
    box: DOMRect,
    table: DOMRect,
  ): { column: number; left: number; width: number; line: number; top: number; height: number } {
    const origin = box.left + this.dom.clientLeft - this.dom.scrollLeft;
    return {
      column: zone.column,
      left: zone.start - origin,
      width: zone.end - zone.start,
      line: zone.line - zone.start,
      top: table.top - box.top - this.dom.clientTop,
      height: table.height,
    };
  }

  private applyHandlePlace(plan: {
    column: number;
    left: number;
    width: number;
    line: number;
    top: number;
    height: number;
  }): void {
    const { column, left, width, line, top, height } = plan;
    this.column = column;
    const prev = this.lastHandle;
    if (
      prev &&
      !this.handle.hidden &&
      prev.left === left &&
      prev.width === width &&
      prev.line === line &&
      prev.top === top &&
      prev.height === height
    ) {
      return;
    }
    this.lastHandle = { left, width, line, top, height };
    this.handle.style.left = `${left}px`;
    this.handle.style.width = `${width}px`;
    this.handle.style.marginLeft = "0px";
    this.handle.style.setProperty("--md-col-line", `${line}px`);
    this.handle.style.top = `${top}px`;
    this.handle.style.height = `${height}px`;
    if (this.handle.hidden) this.handle.hidden = false;
  }

  private place(
    zone: { column: number; line: number; start: number; end: number },
    box: DOMRect,
    table: DOMRect,
  ): void {
    this.applyHandlePlace(this.planHandlePlace(zone, box, table));
  }

  /** Shows the handle on the right boundary of `column` (during a drag and after a fit). */
  private show(column: number): void {
    const box = this.dom.getBoundingClientRect();
    const table = this.table.getBoundingClientRect();
    const zone = this.zones(box, table)[column];
    if (zone && zone.end > zone.start) this.place(zone, box, table);
    else this.hide();
  }

  private hide(): void {
    if (!this.handle.hidden) this.handle.hidden = true;
    this.column = -1;
    this.lastHandle = null;
  }

  private readonly startDrag = (event: MouseEvent): void => {
    if (event.button !== 0 || this.column < 0 || event.detail > 1) return;
    event.preventDefault();
    event.stopPropagation();
    const column = this.column;
    const start = event.clientX;
    const widths = this.measured();
    const initial = widths[column];
    if (initial === undefined) return;
    const view = this.dom.ownerDocument.defaultView;
    this.dragging = true;
    this.dom.classList.add("md-col-resizing");
    let dragFrame = 0;
    let pendingClientX: number | undefined;
    const applyDrag = (clientX: number) => {
      const nextWidth = Math.max(MIN_COLUMN_WIDTH, initial + clientX - start);
      if (nextWidth === widths[column]) return;
      widths[column] = nextWidth;
      this.layout(widths);
      this.show(column);
    };
    const cancelDragFrame = () => {
      if (dragFrame && view?.cancelAnimationFrame) view.cancelAnimationFrame(dragFrame);
      dragFrame = 0;
    };
    const move = (next: MouseEvent) => {
      pendingClientX = next.clientX;
      if (dragFrame) return;
      if (view?.requestAnimationFrame) {
        dragFrame = view.requestAnimationFrame(() => {
          dragFrame = 0;
          if (!this.dragging || pendingClientX === undefined) return;
          const x = pendingClientX;
          pendingClientX = undefined;
          applyDrag(x);
        });
      } else {
        const x = pendingClientX;
        pendingClientX = undefined;
        applyDrag(x);
      }
    };
    // The mouseup, or a move with the button up or the window's blur when the release happened
    // where the page never heard it (watchPress): the column keeps the width it was dragged to.
    const up = (next: MouseEvent | undefined) => {
      cancelDragFrame();
      const finalX = next ? next.clientX : pendingClientX;
      pendingClientX = undefined;
      if (finalX !== undefined) applyDrag(finalX);
      if (next) this.pointer = { x: next.clientX, y: next.clientY };
      this.stopDrag = undefined;
      this.dragging = false;
      this.dom.classList.remove("md-col-resizing");
      this.save(widths);
    };
    this.stopDrag?.();
    const stopWatch = watchPress(this.dom.ownerDocument, { events: "mouse", move, end: (_how, next) => up(next) });
    this.stopDrag = () => {
      cancelDragFrame();
      stopWatch();
    };
  };

  /** Double-click: the column fits its content (the other columns keep their widths). */
  private readonly fit = (event: MouseEvent): void => {
    event.preventDefault();
    event.stopPropagation();
    const column = this.column;
    if (column < 0) return;
    const saved = this.widths?.get(this.index(), tableHeaderKey(this.node));
    // The natural width: the auto layout's width for this column.
    this.layout(null);
    const natural = this.measured()[column];
    if (saved && natural !== undefined) {
      const widths = saved.map((width, at) => (at === column ? natural : width));
      this.layout(widths);
      this.save(widths);
    }
    this.show(column);
  };

  override ignoreMutation(record: ViewMutationRecord): boolean {
    const target = record.target as Node;
    if (target === this.handle || this.handle.contains(target)) return true;
    if (record.type === "childList" && target === this.dom) return true;
    if (record.type === "attributes" && target === this.dom) return true;
    return super.ignoreMutation(record);
  }

  stopEvent(event: Event): boolean {
    return this.handle.contains(event.target as Node);
  }

  destroy(): void {
    this.destroyed = true;
    this.stopVisibility();
    this.stopDrag?.();
    this.stopDrag = undefined;
    this.unfade();
    this.dom.removeEventListener("mousemove", this.hover);
    this.dom.removeEventListener("mouseleave", this.leave);
    this.dom.removeEventListener("scroll", this.layoutChanged);
    this.dom.removeEventListener("wheel", this.shiftWheel);
    this.stopResize();
    this.unsubscribe();
  }
}

/** `headerKey` of a table node's first row. */
export function tableHeaderKey(table: ProseNode): string {
  const cells: string[] = [];
  table.firstChild?.forEach((cell) => cells.push(cell.textContent.trim()));
  return headerKey(cells);
}

/** The cell (table_cell or table_header) around the selection's head, with its position. */
function cellAround(state: EditorState): { node: ProseNode; pos: number } | null {
  const { $head } = state.selection;
  for (let depth = $head.depth; depth > 0; depth--) {
    const role = $head.node(depth).type.spec.tableRole;
    if (role === "cell" || role === "header_cell") return { node: $head.node(depth), pos: $head.before(depth) };
  }
  return null;
}

export type TableAction =
  | "addRowBefore"
  | "addRowAfter"
  | "addColumnBefore"
  | "addColumnAfter"
  | "deleteRow"
  | "deleteColumn"
  | "deleteTable";

export interface TableEditCapabilities {
  inTable: boolean;
  canAddRowAbove: boolean;
  canDeleteRow: boolean;
  canDeleteColumn: boolean;
}

export interface TablePointerTarget {
  target: EventTarget | null;
  clientX: number;
  clientY: number;
  buttons?: number;
}

/** Inserts an empty body row at 0-based index `atRow` (1..height, preserving column alignment) and focuses `column`. */
function insertBodyRow(state: EditorState, schema: Schema, atRow: number, column = 0) {
  const table = findTable(state.selection.$head);
  if (!table) return null;
  const map = TableMap.get(table.node);
  if (atRow < 1 || atRow > map.height) return null;
  const cells = Array.from({ length: map.width }, (_, index) =>
    schema.nodes.table_cell!.createAndFill({
      alignment: table.node.nodeAt(map.map[index]!)?.attrs.alignment ?? "left",
    })!,
  );
  const rowNode = schema.nodes.table_row!.create(null, cells);
  let pos = table.start;
  for (let index = 0; index < atRow; index++) pos += table.node.child(index).nodeSize;
  const tr = state.tr.insert(pos, rowNode);
  const targetColumn = Math.max(0, Math.min(column, map.width - 1));
  let cellOffset = pos + 1;
  for (let index = 0; index < targetColumn; index++) cellOffset += rowNode.child(index).nodeSize;
  tr.setSelection(TextSelection.near(tr.doc.resolve(cellOffset + 1)));
  return tr.scrollIntoView();
}

/** Whether `state.selection` is a CellSelection covering every cell of its table. */
function isWholeTableSelected(state: EditorState): boolean {
  if (!(state.selection instanceof CellSelection) || !isInTable(state)) return false;
  const rect = selectedRect(state);
  return rect.left === 0 && rect.top === 0 && rect.right === rect.map.width && rect.bottom === rect.map.height;
}

/** Whether the selection is in a table and which GFM-valid table edits are available there. */
export function tableEditCapabilities(state: EditorState): TableEditCapabilities {
  if (!isInTable(state)) {
    return { inTable: false, canAddRowAbove: false, canDeleteRow: false, canDeleteColumn: false };
  }
  const rect = selectedRect(state);
  const selectedRows = rect.bottom - rect.top;
  const selectedCols = rect.right - rect.left;
  return {
    inTable: true,
    // GFM tables require row 0 to stay the single `table_header_row`, followed by `table_row+`.
    canAddRowAbove: rect.top > 0,
    canDeleteRow: rect.top > 0 && rect.map.height - selectedRows >= 2,
    canDeleteColumn: rect.map.width - selectedCols >= 1,
  };
}

/** Runs a GFM-safe table edit on the active table selection. Returns true when applied. */
export function runTableAction(view: EditorView, action: TableAction): boolean {
  if (!view.editable) return false;
  const { state } = view;
  const caps = tableEditCapabilities(state);
  if (!caps.inTable) return false;
  const rect = selectedRect(state);
  switch (action) {
    case "addRowBefore": {
      if (!caps.canAddRowAbove) return false;
      const tr = insertBodyRow(state, state.schema, rect.top, rect.left);
      if (!tr) return false;
      view.dispatch(tr);
      return true;
    }
    case "addRowAfter": {
      const tr = insertBodyRow(state, state.schema, rect.bottom, rect.left);
      if (!tr) return false;
      view.dispatch(tr);
      return true;
    }
    case "addColumnBefore":
      return addColumnBefore(state, view.dispatch);
    case "addColumnAfter":
      return addColumnAfter(state, view.dispatch);
    case "deleteRow":
      return caps.canDeleteRow && deleteRow(state, view.dispatch);
    case "deleteColumn":
      return caps.canDeleteColumn && deleteColumn(state, view.dispatch);
    case "deleteTable":
      return deleteTable(state, view.dispatch);
  }
}

/** Whether `selection` already lives inside (or covers) the cell starting at `cellPos`. */
function selectionCoversCell(selection: Selection, cellPos: number): boolean {
  if (selection instanceof CellSelection) {
    let covered = false;
    selection.forEachCell((_cell, pos) => {
      if (pos === cellPos) covered = true;
    });
    return covered;
  }
  return cellBefore(selection.$from) === cellPos && cellBefore(selection.$to) === cellPos;
}

/**
 * Resolves a right-clicked target inside `view` to its table cell (moving selection there unless it
 * already covers that cell) and returns the table capabilities, or null outside a table.
 */
export function selectTableCellForTarget(view: EditorView, at?: TablePointerTarget): TableEditCapabilities | null {
  if (!at) {
    const caps = tableEditCapabilities(view.state);
    return caps.inTable ? caps : null;
  }
  const element = at.target instanceof Element ? at.target : at.target instanceof Node ? at.target.parentElement : null;
  const cell = element?.closest("td, th") ?? null;
  let cellPos = -1;
  if (cell && view.dom.contains(cell)) {
    try {
      const domPos = view.posAtDOM(cell, 0);
      cellPos = cellBefore(view.state.doc.resolve(domPos));
    } catch {
      cellPos = -1;
    }
  } else if (element?.closest("table") && view.dom.contains(element)) {
    const hit = view.posAtCoords({ left: at.clientX, top: at.clientY });
    if (hit) cellPos = cellBefore(view.state.doc.resolve(hit.pos));
  } else if (element === view.dom && (at.buttons ?? 0) === 0) {
    // Keyboard context menu (Shift+F10 / ContextMenu key) on the editor root: use the current selection.
    const caps = tableEditCapabilities(view.state);
    return caps.inTable ? caps : null;
  }
  if (cellPos < 0) return null;
  if (!selectionCoversCell(view.state.selection, cellPos)) {
    view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(cellPos + 1), 1)));
  }
  const caps = tableEditCapabilities(view.state);
  return caps.inTable ? caps : null;
}

/** The caret at the start of cell (`row`, `column`) of the table around the selection. */
function caretInCell(state: EditorState, row: number, column: number) {
  const table = findTable(state.selection.$head);
  if (!table) return null;
  const map = TableMap.get(table.node);
  const cell = map.map[row * map.width + column];
  if (cell === undefined) return null;
  return state.tr.setSelection(TextSelection.near(state.doc.resolve(table.start + cell + 1))).scrollIntoView();
}

/** Obsidian's table keys. Returns true when it handled the key. */
export function tableKeyDown(view: EditorView, event: KeyboardEvent, schema: Schema | null): boolean {
  const { state } = view;
  const plain = !event.altKey && !event.ctrlKey && !event.metaKey;
  if (event.key === "Escape" && state.selection instanceof CellSelection) {
    view.dispatch(state.tr.setSelection(TextSelection.near(state.selection.$headCell, 1)));
    return true;
  }
  if (!isInTable(state) || !schema) return false;

  if ((event.key === "Backspace" || event.key === "Delete") && plain && isWholeTableSelected(state)) {
    if (view.editable) deleteTable(state, view.dispatch);
    return true;
  }

  if (event.key === "a" && event.metaKey && !event.altKey && !event.ctrlKey && !event.shiftKey) {
    if (state.selection instanceof CellSelection) {
      if (!isWholeTableSelected(state)) return selectTable(view);
      // The whole table is selected: Cmd-A goes on to the whole document. Selected here, not left
      // to the base keymap's Mod-a: that binding is Ctrl-A wherever navigator.platform is not a Mac.
      view.dispatch(state.tr.setSelection(new AllSelection(state.doc)));
      return true;
    }
    const cell = cellAround(state);
    if (!cell) return false;
    const from = cell.pos + 2;
    const to = cell.pos + cell.node.nodeSize - 2;
    if (state.selection.from === from && state.selection.to === to) return selectTable(view);
    view.dispatch(state.tr.setSelection(TextSelection.create(state.doc, from, to)));
    return true;
  }

  if (event.key === "Enter" && plain && !event.shiftKey) {
    if (state.selection instanceof CellSelection) return false;
    const rect = selectedRect(state);
    const tr =
      rect.top + 1 < rect.map.height
        ? caretInCell(state, rect.top + 1, rect.left)
        : insertBodyRow(state, schema, rect.top + 1);
    if (tr) view.dispatch(tr);
    return true;
  }

  if (event.key === "Tab" && plain) {
    const direction = event.shiftKey ? -1 : 1;
    if (goToNextCell(direction)(state, view.dispatch)) return true;
    if (direction === 1) {
      const rect = selectedRect(state);
      const tr = insertBodyRow(state, schema, rect.map.height);
      if (tr) view.dispatch(tr);
    }
    // Tab never moves the focus out of the document while the caret is in a table.
    return true;
  }
  return false;
}

function selectTable(view: EditorView): boolean {
  const table = findTable(view.state.selection.$head);
  if (!table) return false;
  const map = TableMap.get(table.node);
  const first = view.state.doc.resolve(table.start + map.map[0]!);
  const last = view.state.doc.resolve(table.start + map.map[map.map.length - 1]!);
  view.dispatch(view.state.tr.setSelection(new CellSelection(first, last)));
  return true;
}

/** The selected cells as rows of cells, with each column's alignment. */
function selectedGrid(state: EditorState): { rows: ProseNode[][]; alignments: string[] } | null {
  if (!(state.selection instanceof CellSelection)) return null;
  const rect = selectedRect(state);
  const rows: ProseNode[][] = [];
  for (let row = rect.top; row < rect.bottom; row++) {
    const cells: ProseNode[] = [];
    for (let column = rect.left; column < rect.right; column++) {
      const cell = rect.table.nodeAt(rect.map.map[row * rect.map.width + column]!);
      if (cell) cells.push(cell);
    }
    rows.push(cells);
  }
  const alignments: string[] = [];
  for (let column = rect.left; column < rect.right; column++)
    alignments.push(String(rect.table.nodeAt(rect.map.map[column]!)?.attrs.alignment ?? "left"));
  return { rows, alignments };
}

const DELIMITER: Record<string, string> = { left: "---", center: ":---:", right: "---:" };

/**
 * A cell selection as a Markdown table: the first selected row is the header, each cell's text
 * is its inline Markdown (`inline`) with `|` escaped.
 */
const TABLE_NEWLINE_RE = /\n+/g;
const TABLE_PIPE_RE = /(?<!\\)\|/g;
const TABLE_HTML_ESCAPE_RE = /[&<>"]/g;
const TABLE_HTML_ENTITIES: Record<string, string> = {
  "&": "&amp;",
  "<": "&lt;",
  ">": "&gt;",
  '"': "&quot;",
};
const escapeTableHtml = (value: string) => value.replace(TABLE_HTML_ESCAPE_RE, (ch) => TABLE_HTML_ENTITIES[ch]!);

export function cellSelectionMarkdown(state: EditorState, inline: (cell: ProseNode) => string): string | null {
  const grid = selectedGrid(state);
  if (!grid || grid.rows.length === 0) return null;
  const line = (cells: string[]) => `| ${cells.join(" | ")} |`;
  const text = (cell: ProseNode) => inline(cell).replace(TABLE_NEWLINE_RE, " ").replace(TABLE_PIPE_RE, "\\|").trim();
  const [header, ...body] = grid.rows;
  const out: string[] = [
    line(header!.map(text)),
    line(grid.alignments.map((alignment) => DELIMITER[alignment] ?? "---")),
  ];
  for (let i = 0; i < body.length; i += 1) out.push(line(body[i]!.map(text)));
  return out.join("\n");
}

/** A cell selection as an HTML table (for spreadsheets and rich paste targets). */
export function cellSelectionHTML(state: EditorState): string | null {
  const grid = selectedGrid(state);
  if (!grid) return null;
  let out = "<table>";
  for (let r = 0; r < grid.rows.length; r += 1) {
    const row = grid.rows[r]!;
    const tag = r === 0 ? "th" : "td";
    out += "<tr>";
    for (let c = 0; c < row.length; c += 1) {
      out += `<${tag}>${escapeTableHtml(row[c]!.textContent)}</${tag}>`;
    }
    out += "</tr>";
  }
  return `${out}</table>`;
}

/** Copy and cut of a cell selection: a Markdown table and an HTML table. Returns true when handled. */
export function tableClipboard(
  view: EditorView,
  event: ClipboardEvent,
  inline: (cell: ProseNode) => string,
  readOnly: boolean,
): boolean {
  const markdown = cellSelectionMarkdown(view.state, inline);
  if (markdown === null || !event.clipboardData) return false;
  event.preventDefault();
  event.clipboardData.clearData();
  event.clipboardData.setData("text/plain", markdown);
  event.clipboardData.setData("text/html", cellSelectionHTML(view.state) ?? "");
  if (event.type === "cut" && !readOnly) {
    // Cut empties the cells and keeps the table's shape, as Obsidian does.
    const { state } = view;
    const tr = state.tr;
    (state.selection as CellSelection).forEachCell((cell, pos) => {
      const from = tr.mapping.map(pos + 1);
      const to = tr.mapping.map(pos + cell.nodeSize - 1);
      tr.replaceWith(from, to, state.schema.nodes.paragraph!.create());
    });
    view.dispatch(tr);
  }
  return true;
}

/**
 * A drag from a cell out of its table selects text from the press to the pointer, as a drag
 * between paragraphs does. Inside the table, prosemirror-tables' cell selection stays.
 */
export const tableDragOutPlugin = $prose(
  () =>
    new Plugin({
      props: {
        handleDOMEvents: {
          mousedown(view, event) {
            if (event.button !== 0 || event.shiftKey || event.metaKey || event.ctrlKey || event.altKey) return false;
            if (!(event.target as Element | null)?.closest?.("td, th")) return false;
            const press = view.posAtCoords({ left: event.clientX, top: event.clientY });
            const table = press ? findTable(view.state.doc.resolve(press.pos)) : null;
            if (!press || !table) return false;
            const anchor = press.pos;
            const tablePos = table.pos;
            const move = (moved: MouseEvent) => {
              if (view.isDestroyed) return stop();
              const hit = view.posAtCoords({ left: moved.clientX, top: moved.clientY });
              if (!hit) return;
              const { doc } = view.state;
              const $head = doc.resolve(hit.pos);
              if (findTable($head)?.pos === tablePos) return;
              const selection = TextSelection.between(doc.resolve(Math.min(anchor, doc.content.size)), $head);
              if (!selection.eq(view.state.selection)) view.dispatch(view.state.tr.setSelection(selection));
            };
            // Ends on the mouseup, a move with the button up, or the window's blur (watchPress): a
            // release the page never heard leaves no move extending the selection.
            const stop = watchPress(view.dom.ownerDocument, { events: "mouse", move, end: () => {} });
            return false;
          },
        },
      },
    }),
);

/** The position before the table cell that holds `$pos`, or -1 outside a cell. */
function cellBefore($pos: ResolvedPos): number {
  for (let depth = $pos.depth; depth > 0; depth--) {
    const role = $pos.node(depth).type.spec.tableRole;
    if (role === "cell" || role === "header_cell") return $pos.before(depth);
  }
  return -1;
}

/**
 * Whether `next` is prosemirror-tables' normalization of `selection`, a text selection from one
 * cell into another: its from cell's text (a head at the next cell's start) or a caret at its from
 * (a selection between two cells' edges). tableEditing's appendTransaction makes it.
 */
function normalizesAcrossCells(selection: Selection, next: Selection): boolean {
  if (!(selection instanceof TextSelection) || !(next instanceof TextSelection)) return false;
  const from = cellBefore(selection.$from);
  if (from < 0 || from === cellBefore(selection.$to)) return false;
  return (
    (next.from === selection.$from.start() && next.to === selection.$from.end()) ||
    (next.empty && next.from === selection.from)
  );
}

/**
 * Pointer selection in tables is text selection (user 2026-10-28). prosemirror-tables turns a drag
 * that crosses into another cell, and a Shift-click from a caret into another cell, into a cell
 * selection; both start with a transaction that sets `tableEditingKey` to the anchor cell. This
 * plugin drops that start unless a cell selection already exists (Cmd-A, then Shift-click extends
 * it), so the browser's own drag selection goes on, and it does the Shift-click itself as a text
 * selection from the anchor to the click.
 *
 * While the button is down it also drops prosemirror-tables' normalization of the drag's text
 * selection: when the pointer crosses a cell's edge, the head lands at the next cell's start, and
 * tableEditing cuts the selection to the first cell's text (or a caret). Chromium waits for the
 * mouseup to write the editor's selection back to the page; WebKit, which the app draws in, writes
 * it at once, and its drag then stayed on the first cell ("Ada" for a drag from Ada to Navy).
 */
export const tableTextSelectPlugin = $prose(() => {
  // Whether the primary button went down in a cell of this editor and is still down; `release`
  // ends it. A press can end without a mouseup reaching the page (released over another app or
  // after a switch away), so the window's blur and a move with the button up end it too, as does
  // the editor's destroy: a stuck flag would drop a keyboard caret move out of a cross-cell
  // selection. A key does not: Shift or Cmd pressed mid-drag leaves the button down.
  let dragging = false;
  let release: (() => void) | undefined;
  return new Plugin({
    view: () => ({ destroy: () => release?.() }),
    filterTransaction(tr, state) {
      if (
        dragging &&
        tr.steps.length === 0 &&
        tr.selectionSet &&
        tr.getMeta("pointer") !== true &&
        normalizesAcrossCells(state.selection, tr.selection)
      )
        return false;
      const anchor = tr.getMeta(tableEditingKey) as number | undefined;
      if (typeof anchor !== "number" || anchor < 0) return true;
      return !(tr.selection instanceof CellSelection) || state.selection instanceof CellSelection;
    },
    props: {
      handleDOMEvents: {
        mousedown(view, event) {
          if (event.button !== 0 || event.metaKey || event.ctrlKey || event.altKey) return false;
          if (!(event.target as Element | null)?.closest?.("td, th")) return false;
          if (!event.shiftKey) {
            const window = view.dom.ownerDocument.defaultView;
            if (!window) return false;
            release?.();
            dragging = true;
            const ends = ["mouseup", "dragstart"] as const;
            const moved = (move: MouseEvent) => {
              if ((move.buttons & 1) === 0) stop();
            };
            const stop = () => {
              dragging = false;
              release = undefined;
              for (const type of ends) window.removeEventListener(type, stop, true);
              window.removeEventListener("mousemove", moved, true);
              window.removeEventListener("blur", stop);
            };
            for (const type of ends) window.addEventListener(type, stop, true);
            window.addEventListener("mousemove", moved, { capture: true, passive: true });
            // Not capturing: the press itself moves focus into the editor, and that element's blur
            // reaches a capturing window listener. Only the window's own blur ends the press.
            window.addEventListener("blur", stop);
            release = stop;
            return false;
          }
          const { state } = view;
          if (state.selection instanceof CellSelection) return false;
          const hit = view.posAtCoords({ left: event.clientX, top: event.clientY });
          if (!hit) return false;
          const selection = TextSelection.between(state.selection.$anchor, state.doc.resolve(hit.pos));
          event.preventDefault();
          if (!selection.eq(state.selection)) view.dispatch(state.tr.setSelection(selection));
          return true;
        },
      },
    },
  });
});
