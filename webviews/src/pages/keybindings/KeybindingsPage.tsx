// The Keyboard Shortcuts page (plans/cmux-next/keybindings.md 8). State lives in
// `KeybindingsStore`; this file only renders it and turns plain keys and clicks into store
// intents. Cmd/Ctrl chords never reach page handlers; recording goes through the app's dispatcher.
// At rest (empty search and All filter), rows are grouped into Settings cards by category; while
// searching or filtering they auto-flatten into one Settings card. Virtualization stays active in
// both modes so 1,000+ bindings mount only the viewport plus overscan and kept rows.
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import {
  memo,
  useCallback,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type FocusEvent,
  type KeyboardEvent,
  type ReactNode,
} from "react";
import { flushSync } from "react-dom";
import { defaultRangeExtractor, useVirtualizer, type Range } from "@tanstack/react-virtual";
import { Button } from "../../ui/Button";
import { focusRoute } from "../../ui/focusRoute";
import { Popover, type UiAnchor, type UiVirtualAnchor } from "../../ui/Popover";
import type { Strings } from "../shared/i18n";
import { ConnectionChip } from "../../ui/ConnectionChip";
import { useConnectionQuiet } from "../../ui/lasting";
import { keycapLegend } from "../../ui/keycapLegend";
import { KeyHint } from "../../ui/KeyHint";
import {
  bindingCounts,
  buildGroupedRows,
  canEditWhen,
  displayStrokes,
  formatCommandTitle,
  isReadOnly,
  keyMatches,
  moveSelection,
  rowIndex,
  rowList,
  sourceLabel,
  strokeCaps,
  type RowGroupMeta,
} from "./model";
import type { KeybindingsStore, Recording } from "./store";
import type { Binding } from "./types";
import { WithFacts } from "../../agent-session/acpmux/chips/FactsHoverCard";

/** Estimated slot heights before the first of each kind is measured. */
const ROW_ESTIMATE = 46;
const GROUP_FIRST_ESTIMATE = 76;
const GROUP_HEAD_ESTIMATE = 96;
/** Top padding of `.keys-scroll`, where the windowed rows start. */
const SCROLL_PAD = 4;
/** Half a viewport of rows above and below the visible ones (keeps scroll smooth without
 * mounting ~32 offscreen rows on the first search keystroke). */
const OVERSCAN = 6;

type SizeKind = "group-first" | "group-head" | "when" | "plain";

function slotSizeKind(binding: Binding, meta: RowGroupMeta | undefined): SizeKind {
  if (meta?.isFirstInGroup) return meta.isFirstGroup ? "group-first" : "group-head";
  return binding.when ? "when" : "plain";
}

function estimateForKind(kind: SizeKind): number {
  if (kind === "group-first") return GROUP_FIRST_ESTIMATE;
  if (kind === "group-head") return GROUP_HEAD_ESTIMATE;
  return ROW_ESTIMATE;
}

const focusOnMount = (node: HTMLInputElement | null) => node?.focus();
const editOnMount = (node: HTMLInputElement | null) => {
  if (!node) return;
  node.focus();
  node.select();
};

/** A plain key: no Cmd, Ctrl or Option (those belong to the app's key dispatcher). */
function plain(event: KeyboardEvent): boolean {
  // Let an IME keep composition Enter and candidate-navigation arrows. WebKit can report only
  // keyCode 229 for the composition commit, so checking isComposing alone is insufficient.
  return (
    !event.defaultPrevented &&
    !event.metaKey &&
    !event.ctrlKey &&
    !event.altKey &&
    !event.nativeEvent.isComposing &&
    event.keyCode !== 229
  );
}

/** IME candidate navigation and commit must stay with the composing text field. */
function composing(event: KeyboardEvent): boolean {
  return event.nativeEvent.isComposing || event.keyCode === 229;
}

const ICONS = {
  keyboard:
    "M2.25 4.25h11.5v7.5H2.25ZM4.5 6.5h.01M6.75 6.5h.01M9 6.5h.01M11.25 6.5h.01M4.5 8.5h.01M11.25 8.5h.01M6.25 9.5h3.5",
  remove: "M8 1.75a6.25 6.25 0 1 0 0 12.5 6.25 6.25 0 0 0 0-12.5ZM5.25 8h5.5",
  reset: "M3 3.25v3.5h3.5M3.4 6.6A5.25 5.25 0 1 1 3.75 10.5",
  close: "M4.5 4.5l7 7M11.5 4.5l-7 7",
  info: "M8 1.75a6.25 6.25 0 1 0 0 12.5 6.25 6.25 0 0 0 0-12.5ZM8 7.25v3.75M8 5v.01",
  conflict: "M8 2.25 14.25 13.25H1.75ZM8 6.5v3M8 11.25v.25",
  search: "M7.25 2.75a4.5 4.5 0 1 0 0 9 4.5 4.5 0 0 0 0-9ZM10.7 10.7l2.8 2.8",
  download: "M8 2.6v7.4m0 0-2.6-2.5M8 10l2.6-2.5M2.8 12.6h10.4",
  upload: "M8 10V2.6m0 0L5.4 5.1M8 2.6l2.6 2.5M2.8 12.6h10.4",
  lock: "M4.25 7.25h7.5a1 1 0 0 1 1 1v4a1 1 0 0 1-1 1h-7.5a1 1 0 0 1-1-1v-4a1 1 0 0 1 1-1ZM5.75 7.25V5.5a2.25 2.25 0 0 1 4.5 0v1.75",
};

function Icon({ name }: { name: keyof typeof ICONS }) {
  return (
    <svg className="keys-icon" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true">
      <path
        d={ICONS[name]}
        fill="none"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function Keycaps({ display }: { display: string }) {
  return (
    <span className="keys-caps">
      {displayStrokes(display).map((stroke, index) => (
        // oxlint-disable-next-line react/no-array-index-key
        <KeyHint key={index} keys={stroke} />
      ))}
    </span>
  );
}

const GroupHeader = memo(function GroupHeader({
  title,
  count,
  first,
}: {
  title: string;
  count: number;
  first: boolean;
}) {
  return (
    <div className={first ? "keys-group-header first" : "keys-group-header"} role="presentation">
      <h2 className="keys-group-title">
        <span>{title}</span>
        <span className="keys-group-count">· {count}</span>
      </h2>
    </div>
  );
});

const compareNumericAsc = (a: number, b: number) => a - b;

function ensureSizeMap(ref: { current: Map<SizeKind, number> | null }): Map<SizeKind, number> {
  if (!ref.current) ref.current = new Map();
  return ref.current;
}

function ensureElementSet(ref: { current: Set<HTMLElement> | null }): Set<HTMLElement> {
  if (!ref.current) ref.current = new Set();
  return ref.current;
}

export function KeybindingsPage({ store, strings }: { store: KeybindingsStore; strings: Strings }) {
  const snap = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const { t } = strings;
  const disconnected = snap.connection === "disconnected";
  // A lost link keeps the list on screen and says so only once it lasts (ui/lasting.ts): a daemon
  // restart drops it for a few seconds, and the person has nothing to do (Leo, 2026-11-14).
  const downLasting = useConnectionQuiet(disconnected);
  const searchRecording = snap.recording?.target === "search";
  const sameKeyActive = Boolean(snap.keyFilter?.exact);
  const isFlat = Boolean(snap.text.trim() || snap.keyFilter || searchRecording || snap.filter !== "all");

  const counts = useMemo(() => bindingCounts(snap.bindings), [snap.bindings]);
  const grouped = useMemo(() => (isFlat ? undefined : buildGroupedRows(snap.rows)), [isFlat, snap.rows]);
  const orderedRows = grouped ? grouped.rows : snap.rows;
  const groupMeta = grouped?.meta;

  const list = useMemo(() => rowList(orderedRows), [orderedRows]);
  const selectedIndex = rowIndex(list, snap.selection);
  const selected = selectedIndex < 0 ? undefined : orderedRows[selectedIndex];
  const rowRecording = snap.recording?.target === "row" ? snap.recording : undefined;
  // The row that holds focus (a click on its keys or `when` focuses a control in it) stays mounted.
  const [focusedRow, setFocusedRow] = useState<string | undefined>(undefined);
  // The row Tab or Shift-Tab is moving focus to, mounted for that move (then it is `focusedRow`).
  const [tabRow, setTabRow] = useState<string | undefined>(undefined);
  // Kept mounted however far the list scrolls: Up/Down move from the selection, keys go to the
  // focused row, the `when` editor and the recorder's anchor live in theirs.
  const kept = [
    selectedIndex,
    rowIndex(list, focusedRow),
    rowIndex(list, tabRow),
    rowIndex(list, snap.editing),
    rowIndex(list, rowRecording?.row),
  ];
  const scroller = useRef<HTMLDivElement | null>(null);
  const [scrollMargin, setScrollMargin] = useState(SCROLL_PAD);
  const listBody = useRef<HTMLDivElement | null>(null);
  const body = useCallback((node: HTMLDivElement | null) => {
    listBody.current = node;
    if (!node) return;
    const doc = node.ownerDocument;
    let active = true;
    let pending = isPageHidden(doc);
    let lastMargin = -1;
    const applyMargin = (next: number) => {
      if (!active) return;
      lastMargin = next;
      setScrollMargin((previous) => (previous === next ? previous : next));
    };
    if (!pending) applyMargin(SCROLL_PAD + node.offsetTop);
    const head = node.previousElementSibling;
    if (!head) {
      if (!pending) {
        return () => {
          active = false;
          listBody.current = null;
        };
      }
      const stopVisibility = onPageVisibilityChange((hidden) => {
        if (!hidden && pending) {
          pending = false;
          applyMargin(SCROLL_PAD + node.offsetTop);
        }
      }, doc);
      return () => {
        active = false;
        stopVisibility();
        listBody.current = null;
      };
    }
    let observing = false;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        if (head.clientHeight <= 0 && head.clientWidth <= 0 && node.clientWidth <= 0) return;
        const next = SCROLL_PAD + node.offsetTop;
        if (next !== lastMargin) applyMargin(next);
      }
    }, doc);
    const stopResize = observeElementResize(head, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      if (head.clientHeight <= 0 && head.clientWidth <= 0 && node.clientWidth <= 0) return;
      const next = SCROLL_PAD + node.offsetTop;
      if (next === lastMargin) return;
      const commit = () => applyMargin(next);
      return observing ? () => flushSync(commit) : commit;
    });
    observing = true;
    return () => {
      active = false;
      stopVisibility();
      stopResize();
      listBody.current = null;
    };
  }, []);
  // One function per list: TanStack measures every row again when it changes.
  const rowKey = useCallback((index: number) => list.ids[index]!, [list]);
  // The first mounted slot of each kind sizes every unmounted one of that kind.
  const sizes = useRef<Map<SizeKind, number> | null>(null);
  // react-doctor-disable-next-line react-hooks-js/incompatible-library -- TanStack Virtual returns functions the React Compiler cannot memoize safely, so the keybindings page stays uncompiled on purpose; it windows grouped cards and flat rows between spacers while keeping selected, focused, editing and recording rows mounted.
  const virtualizer = useVirtualizer({
    count: list.ids.length,
    getScrollElement: () => scroller.current,
    estimateSize: (index) => {
      const kind = slotSizeKind(list.rows[index]!, groupMeta?.[index]);
      return sizes.current?.get(kind) ?? estimateForKind(kind);
    },
    // Avoid forced synchronous offsetHeight layouts during search keystrokes: use ResizeObserver's
    // borderBoxSize once the browser finishes its own layout pass, and reuse cached per-kind heights
    // during synchronous commits (measuring each SizeKind once on first encounter so environments
    // without ResizeObserver borderBoxSize still learn real slot heights).
    measureElement: (element, entry, instance) => {
      const el = element as HTMLElement;
      const kind = el.dataset.size as SizeKind | undefined;
      const box = entry?.borderBoxSize?.[0];
      if (box) {
        const size = Math.round(box.blockSize);
        if (kind && size > 0) ensureSizeMap(sizes).set(kind, size);
        return size;
      }
      const index = instance.indexFromElement(element);
      const key = instance.options.getItemKey(index);
      const cached = instance.itemSizeCache.get(key);
      if (cached !== undefined) return cached;
      if (kind) {
        const known = sizes.current?.get(kind);
        if (known !== undefined) return known;
        const measured = el.offsetHeight;
        if (measured > 0) {
          ensureSizeMap(sizes).set(kind, measured);
          return measured;
        }
      }
      return instance.options.estimateSize(index);
    },
    getItemKey: rowKey,
    indexAttribute: "data-vindex",
    overscan: OVERSCAN,
    scrollMargin,
    rangeExtractor: (range: Range) => {
      const indexes = defaultRangeExtractor(range);
      let added = false;
      for (let i = 0; i < kept.length; i += 1) {
        const index = kept[i]!;
        if (index >= 0 && !indexes.includes(index)) {
          indexes.push(index);
          added = true;
        }
      }
      if (added) indexes.sort(compareNumericAsc);
      return indexes;
    },
  });
  // A row's place (`data-vindex` on the slot, `data-index` and `aria-rowindex` on `.keys-row`) is
  // written imperatively so removing a row never redraws unchanged siblings. Ref callbacks only
  // write attributes and queue mounted slots; all offsetHeight / measureElement reads run together
  // in one batched pass in useLayoutEffect so N newly mounted slots trigger 1 layout, not N.
  const places = useRef(list.index);
  places.current = list.index;
  const pendingMeasure = useRef<Set<HTMLElement> | null>(null);
  const unmountedSlots = useRef(false);
  const measure = useCallback((node: HTMLElement | null) => {
    if (node) {
      placeSlot(node, places.current);
      ensureElementSet(pendingMeasure).add(node);
    } else {
      unmountedSlots.current = true;
    }
  }, []);
  const prevList = useRef(list);
  const prevFlat = useRef(isFlat);
  // A new selection scrolls its row into view; the selected row is always mounted.
  const revealed = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    const bodyEl = listBody.current;
    // Phase 1 (writes only): update surviving slots' indices when the row list changed.
    if (prevList.current !== list) {
      prevList.current = list;
      if (bodyEl) {
        const children = bodyEl.children;
        for (let i = 0; i < children.length; i += 1) {
          const child = children[i] as HTMLElement;
          if (child.classList.contains("keys-slot")) placeSlot(child, list.index);
        }
      }
    }
    // Phase 2 (pure JS cache maintenance): coalesce unmount cleanup and grouped<->flat resets.
    if (unmountedSlots.current) {
      unmountedSlots.current = false;
      virtualizer.measureElement(null);
    }
    const flatChanged = prevFlat.current !== isFlat;
    if (flatChanged) {
      prevFlat.current = isFlat;
      virtualizer.measure();
    }
    // Phase 3 (register with ResizeObserver; zero forced synchronous layout once each SizeKind is
    // seeded): custom measureElement uses ResizeObserver borderBoxSize after layout and reuses
    // cached per-kind heights synchronously. If a new SizeKind was just learned, refresh unmounted
    // estimates once so virtual offsets stay exact for offscreen rows.
    const knownKindsBefore = sizes.current?.size ?? 0;
    const seedKindHeight = (slot: HTMLElement) => {
      const kind = slot.dataset.size as SizeKind | undefined;
      if (kind && !sizes.current?.has(kind)) {
        const height = slot.offsetHeight;
        if (height > 0) ensureSizeMap(sizes).set(kind, height);
      }
    };
    const pendingSet = pendingMeasure.current;
    if (flatChanged && bodyEl) {
      const children = bodyEl.children;
      for (let i = 0; i < children.length; i += 1) {
        const slot = children[i] as HTMLElement;
        if (!slot.classList.contains("keys-slot")) continue;
        seedKindHeight(slot);
        virtualizer.measureElement(slot);
      }
      pendingSet?.clear();
    } else if (pendingSet && pendingSet.size > 0) {
      for (const slot of pendingSet) {
        if (!slot.isConnected) continue;
        seedKindHeight(slot);
        virtualizer.measureElement(slot);
      }
      pendingSet.clear();
    }
    if ((sizes.current?.size ?? 0) > knownKindsBefore) virtualizer.measure();
    // Phase 4 (selection reveal): skip scrollIntoView when row 0 is already at the top.
    if (snap.selection !== revealed.current) {
      revealed.current = snap.selection;
      if (selectedIndex >= 0 && (selectedIndex > 0 || (scroller.current?.scrollTop ?? 0) > 0)) {
        scroller.current
          ?.querySelector<HTMLElement>(`.keys-row[data-index="${selectedIndex}"]`)
          ?.scrollIntoView?.({ block: "nearest" });
      }
    }
  });
  const rowFocus = (event: FocusEvent) => {
    setFocusedRow((event.target as Element).closest<HTMLElement>(".keys-row")?.dataset.row);
    setTabRow(undefined);
  };
  const rowBlur = (event: FocusEvent<HTMLElement>) => {
    if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setFocusedRow(undefined);
  };
  // The recording row's keys, read each time the recorder is placed.
  const [recordingKeys] = useState<UiVirtualAnchor>(() => ({
    getBoundingClientRect: () =>
      (document.querySelector(".keys-row.recording .keys-key-button") ?? document.body).getBoundingClientRect(),
  }));

  // Tab walks every row's controls, not only the mounted rows': from a row's last control (or from
  // the grid itself) it mounts the next row that has controls, scrolls it in and focuses its first;
  // Shift-Tab from a row's first control does the same for the row before.
  const tabKeys = (event: KeyboardEvent<HTMLElement>): boolean => {
    const table = event.currentTarget;
    const target = event.target as HTMLElement;
    const back = event.shiftKey;
    let from = -1;
    if (target === table) {
      if (back) return false;
    } else {
      const own = target.closest<HTMLElement>(".keys-row");
      if (!own || tabbables(own).at(back ? 0 : -1) !== target) return false;
      from = Number(own.dataset.index);
    }
    const to = nextWithControls(list.rows, snap.resettable, from, back ? -1 : 1);
    if (to < 0) return false;
    flushSync(() => setTabRow(list.ids[to]));
    const next = table.querySelector<HTMLElement>(`.keys-row[data-index="${to}"]`);
    const control = next ? tabbables(next).at(back ? -1 : 0) : undefined;
    if (!next || !control) return false;
    next.scrollIntoView?.({ block: "nearest" });
    return focusRoute(control, "person", "Tab to the next binding's control");
  };

  const tableKeys = (event: KeyboardEvent<HTMLElement>) => {
    if (event.key === "Tab" && plain(event)) {
      if (tabKeys(event)) event.preventDefault();
      return;
    }
    if (!plain(event) || composing(event) || event.shiftKey || snap.editing) return;
    // Return on a focused button belongs to that button.
    const onControl = (event.target as Element).closest?.("button, input") != null;
    if (event.key === "ArrowDown") store.select(moveSelection(list, snap.selection, 1));
    else if (event.key === "ArrowUp") store.select(moveSelection(list, snap.selection, -1));
    else if (event.key === "Enter" && !onControl && selected && !isReadOnly(selected))
      void store.changeKeybinding(selected);
    else return;
    event.preventDefault();
  };

  const searchKeys = (event: KeyboardEvent<HTMLInputElement>) => {
    if (!plain(event) || composing(event) || event.shiftKey) return;
    if (event.key === "Escape" && (snap.text || snap.keyFilter || snap.filter !== "all")) {
      store.resetQuery();
      event.preventDefault();
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      store.select(moveSelection(list, snap.selection, event.key === "ArrowDown" ? 1 : -1));
      event.preventDefault();
    } else if (event.key === "Enter" && selected && !isReadOnly(selected)) {
      void store.changeKeybinding(selected);
      event.preventDefault();
    }
  };

  const hasActiveFilter = Boolean(snap.text.trim() || snap.keyFilter || snap.filter !== "all");

  return (
    <div className="keys-page">
      <header className="keys-header">
        <div className="keys-shell">
          <div className="keys-header-top">
            <h1 className="keys-title">{t("keybindings.page.title")}</h1>
            <div className="keys-header-actions">
              <button
                type="button"
                className="keys-btn keys-import"
                disabled={disconnected}
                onClick={() => void store.importKeymap()}
              >
                <Icon name="download" />
                <span>{t("keybindings.page.importKeymap")}</span>
              </button>
              <button
                type="button"
                className="keys-btn keys-export"
                disabled={disconnected}
                onClick={() => void store.exportKeymap()}
              >
                <Icon name="upload" />
                <span>{t("keybindings.page.exportKeymap")}</span>
              </button>
              <Button
                bare
                className="keys-btn keys-reset-all"
                disabled={disconnected || snap.resettable.size === 0}
                onClick={() => void store.resetAll()}
              >
                <Icon name="reset" />
                <span>Reset All</span>
              </Button>
            </div>
          </div>

          <div className="keys-toolbar">
            <div className={searchRecording ? "keys-search-field recording" : "keys-search-field"}>
              <span className="keys-search-icon" aria-hidden="true">
                <Icon name="search" />
              </span>
              <input
                className="keys-search"
                type="search"
                // Search by keys records in the field itself: its placeholder says so, and how to stop.
                placeholder={t(searchRecording ? "keybindings.page.recordingPlaceholder" : "keybindings.page.search")}
                aria-label={t(searchRecording ? "keybindings.page.recordingKeys" : "keybindings.page.search")}
                value={snap.text}
                // Search and filters stay live while the link comes back. While recording, the app
                // takes every key and the field takes no text of its own; it stays editable so its
                // clear button clears the recorded keys.
                onBeforeInput={searchRecording ? (event) => event.preventDefault() : undefined}
                ref={focusOnMount}
                onChange={(event) => store.setText(event.target.value)}
                onKeyDown={searchKeys}
                aria-controls="keys-table"
              />
              {searchRecording && (
                // The mode, inside the field; how to leave it on hover.
                <WithFacts facts={[{ value: t("keybindings.page.recordingExit") }]}>
                  {(facts) => (
                    <span {...facts} className="keys-search-badge" aria-hidden="true">
                      {t("keybindings.page.recordingKeys")}
                    </span>
                  )}
                </WithFacts>
              )}
              <button
                type="button"
                className={`keys-record${searchRecording ? " on" : ""}`}
                aria-pressed={searchRecording}
                aria-label={t("keybindings.page.record")}
                title={t("keybindings.page.record")}
                disabled={disconnected}
                onClick={() => void store.toggleSearchRecording()}
              >
                <Icon name="keyboard" />
                <span className="keys-record-label">Keys</span>
              </button>
            </div>

            <div className="keys-filter-seg" role="group" aria-label="Filter shortcuts">
              <Button
                bare
                className={`keys-filter-pill${snap.filter === "all" && !sameKeyActive ? " on" : ""}`}
                aria-pressed={snap.filter === "all" && !sameKeyActive}
                onClick={() => store.setFilter("all")}
              >
                <span>All</span>
                <span className="keys-filter-count">({counts.all})</span>
              </Button>
              <Button
                bare
                className={`keys-filter-pill${snap.filter === "modified" && !sameKeyActive ? " on" : ""}`}
                aria-pressed={snap.filter === "modified" && !sameKeyActive}
                onClick={() => store.setFilter("modified")}
              >
                <span>Modified</span>
                <span className="keys-filter-count">({counts.modified})</span>
              </Button>
              <button
                type="button"
                className={`keys-filter-pill keys-conflicts-only${snap.conflictsOnly ? " on" : ""}${counts.conflicts > 0 ? " has-conflicts" : ""}`}
                aria-pressed={snap.conflictsOnly}
                onClick={() => store.setConflictsOnly(!snap.conflictsOnly)}
              >
                <span>Conflicts</span>
                <span className="keys-filter-count">({counts.conflicts})</span>
              </button>
            </div>
          </div>

          {sameKeyActive && (
            <div className="keys-same-key-bar">
              <div className="keys-same-key-left">
                <span>Showing bindings for</span>
                <Keycaps display={snap.keyFilterDisplay || snap.keyFilter?.key || ""} />
              </div>
              <Button bare className="keys-same-key-clear" onClick={() => store.resetQuery()}>
                Clear filter
              </Button>
            </div>
          )}

          {snap.notice && (
            <output className="keys-notice">
              <span>
                {snap.notice.kind === "unsupported"
                  ? t("keybindings.page.unsupported")
                  : strings.format("keybindings.page.failed", snap.notice.message)}
              </span>
              <button
                type="button"
                className="keys-icon-button"
                aria-label={t("keybindings.page.dismiss")}
                onClick={() => store.dismissNotice()}
              >
                <Icon name="close" />
              </button>
            </output>
          )}
        </div>
      </header>
      {snap.recording?.target === "row" && (
        // One recorder for the page, over the recording row's keys: a save gives the row a new
        // identity (a new row element), and the recorder stays open across it.
        <Recorder
          anchor={recordingKeys}
          binding={snap.recording.binding}
          bindings={snap.bindings}
          recording={snap.recording}
          strings={strings}
          store={store}
        />
      )}
      {/* The list stays while the link is down; a corner mark says so once it lasts (ui/ConnectionChip.tsx). */}
      {downLasting ? <ConnectionChip text={t("keybindings.page.disconnected")} /> : null}
      {orderedRows.length === 0 ? (
        <div className="keys-empty-wrap">
          <div className="keys-shell">
            {snap.loading || disconnected ? (
              <div className="keys-empty" />
            ) : (
              <div className="keys-empty-surface">
                <div className="keys-empty">
                  <Icon name="keyboard" />
                  <strong className="keys-empty-title">
                    {t(hasActiveFilter ? "keybindings.page.emptySearch" : "keybindings.page.empty")}
                  </strong>
                  {hasActiveFilter && (
                    <Button bare className="keys-btn keys-empty-reset" onClick={() => store.resetQuery()}>
                      Reset filters
                    </Button>
                  )}
                </div>
              </div>
            )}
          </div>
        </div>
      ) : (
        <div className="keys-scroll" ref={scroller}>
          <div className="keys-shell">
            {isFlat && (
              <div className="keys-flat-meta">
                <span>
                  Showing {orderedRows.length} matching {orderedRows.length === 1 ? "shortcut" : "shortcuts"}
                </span>
              </div>
            )}
            <div
              id="keys-table"
              className={isFlat ? "keys-table is-flat" : "keys-table is-grouped"}
              role="grid"
              aria-label={t("keybindings.page.title")}
              // Every row counts, mounted or not: the header and one per action.
              aria-rowcount={list.ids.length + 1}
              tabIndex={0}
              onKeyDown={tableKeys}
              onFocus={rowFocus}
              onBlur={rowBlur}
            >
              {isFlat && (
                <div className="keys-flat-head" role="row" aria-rowindex={1}>
                  <span role="columnheader" className="keys-head-command">
                    {t("keybindings.page.column.command")}
                  </span>
                  <span role="columnheader" className="keys-head-when">
                    {t("keybindings.page.column.when")}
                  </span>
                  <span role="columnheader" className="keys-head-key">
                    {t("keybindings.page.column.key")}
                  </span>
                  <span role="columnheader" className="keys-head-actions">
                    <span className="keys-visually-hidden">{t("keybindings.page.column.actions")}</span>
                  </span>
                </div>
              )}
              <div className="keys-body" role="rowgroup" ref={body}>
                {windowRows(
                  virtualizer.getVirtualItems(),
                  scrollMargin,
                  virtualizer.getTotalSize() + scrollMargin,
                  (index) => {
                    const binding = list.rows[index]!;
                    const row = list.ids[index]!;
                    const meta = groupMeta?.[index];
                    const kind = slotSizeKind(binding, meta);
                    const groupFirst = isFlat ? false : Boolean(meta?.isFirstInGroup);
                    const groupLast = isFlat ? index === list.ids.length - 1 : Boolean(meta?.isLastInGroup);
                    return (
                      <div key={row} className="keys-slot" data-row={row} data-size={kind} ref={measure}>
                        {meta?.isFirstInGroup && meta.groupTitle !== undefined && meta.groupCount !== undefined && (
                          <GroupHeader
                            title={meta.groupTitle}
                            count={meta.groupCount}
                            first={Boolean(meta.isFirstGroup)}
                          />
                        )}
                        <BindingRow
                          row={row}
                          binding={binding}
                          strings={strings}
                          selected={index === selectedIndex}
                          editing={row === snap.editing}
                          recording={rowRecording?.row === row ? rowRecording : undefined}
                          resettable={snap.resettable.has(binding.command)}
                          groupFirst={groupFirst}
                          groupLast={groupLast}
                          flat={isFlat}
                          store={store}
                        />
                      </div>
                    );
                  },
                )}
              </div>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}

type RowRecording = Extract<Recording, { target: "row" }>;

/** The mounted rows in order, a spacer for each unmounted run between them, and one for the tail. */
function windowRows(
  items: readonly { index: number; start: number; end: number }[],
  top: number,
  bottom: number,
  row: (index: number) => ReactNode,
): ReactNode[] {
  const out: ReactNode[] = [];
  let edge = top;
  for (const item of items) {
    if (item.start > edge) out.push(<Spacer key={`gap:${item.index}`} height={item.start - edge} />);
    out.push(row(item.index));
    edge = item.end;
  }
  if (bottom > edge) out.push(<Spacer key="gap:end" height={bottom - edge} />);
  return out;
}

/** A row's controls in Tab order (BindingRow: its keys, conflicts, `when`, Remove and Reset). */
function tabbables(row: HTMLElement): HTMLElement[] {
  return [...row.querySelectorAll<HTMLElement>("button, input")].filter(
    (control) => !control.matches(":disabled") && control.tabIndex >= 0,
  );
}

/** Whether BindingRow gives `binding` a control Tab stops on: its keys (with Remove and an
 *  editable `when`), a conflict count or Reset. */
function hasControls(binding: Binding, resettable: ReadonlySet<string>): boolean {
  return !isReadOnly(binding) || (binding.conflicts.length > 0 && !binding.removed) || resettable.has(binding.command);
}

/** The nearest row after (`step` 1) or before (-1) `from` with a control, or -1. Read-only rows
 *  have none, so this passes over a run of them, not the table. */
function nextWithControls(
  rows: readonly Binding[],
  resettable: ReadonlySet<string>,
  from: number,
  step: 1 | -1,
): number {
  for (let index = from + step; index >= 0 && index < rows.length; index += step)
    if (hasControls(rows[index]!, resettable)) return index;
  return -1;
}

/** Writes a slot's virtual index and its row's `data-index` and `aria-rowindex` imperatively. */
function placeSlot(slot: HTMLElement, places: ReadonlyMap<string, number>): void {
  const index = places.get(slot.dataset.row ?? "");
  if (index === undefined) return;
  const value = String(index);
  if (slot.dataset.vindex !== value) slot.dataset.vindex = value;
  const last = slot.lastElementChild as HTMLElement | null;
  const row = last?.classList.contains("keys-row") ? last : slot.querySelector<HTMLElement>(":scope > .keys-row");
  if (row && row.dataset.index !== value) {
    row.dataset.index = value;
    row.setAttribute("aria-rowindex", String(index + 2));
  }
}

const Spacer = memo(function Spacer({ height }: { height: number }) {
  return <div className="keys-gap" aria-hidden="true" style={{ height }} />;
});

/** A press in the recorder keeps focus where it was (the search field): its controls unmount
 *  with it, and focus on one would end on nothing. */
const keepFocus = (event: { preventDefault(): void }) => event.preventDefault();

/** A string with `parts` in its `%@` / `%N$@` places ("Already used by <strong>Close Tab</strong>"). */
function fill(text: string, parts: readonly ReactNode[]): ReactNode[] {
  let next = 0;
  const out: ReactNode[] = [];
  let last = 0;
  for (const match of text.matchAll(/%(?:(\d+)\$)?@/g)) {
    out.push(text.slice(last, match.index));
    out.push(parts[match[1] ? Number(match[1]) - 1 : next++] ?? "");
    last = match.index + match[0].length;
  }
  out.push(text.slice(last));
  return out;
}

/** A string with keycaps in its `%@` / `%N$@` places ("Press ⌫ to delete"). */
function withKeys(text: string, keys: readonly string[]) {
  let next = 0;
  const parts: Array<string | { cap: string }> = [];
  let last = 0;
  for (const match of text.matchAll(/%(?:(\d+)\$)?@/g)) {
    parts.push(text.slice(last, match.index));
    parts.push({ cap: keys[match[1] ? Number(match[1]) - 1 : next++] ?? "" });
    last = match.index + match[0].length;
  }
  parts.push(text.slice(last));
  return parts.map((part, index) =>
    typeof part === "string" ? (
      part
    ) : (
      // oxlint-disable-next-line react/no-array-index-key
      <KeyHint key={index} keys={part.cap} />
    ),
  );
}

/** The recorder over a row's keys while it records: "Press ⌫ to delete" (a row with keys), the
 *  keys as large caps (its own until a key comes, then each key as it goes down, modifiers
 *  included) that start over on a click, a warning when another action has them, and a footer
 *  with the action and Close (Escape drops new keys, Return saves them). The app's recorder
 *  answers the keys; the controls are the same intents. Focus stays. */
function Recorder({
  anchor,
  binding,
  bindings,
  recording,
  strings,
  store,
}: {
  anchor: UiAnchor;
  binding: Binding;
  bindings: readonly Binding[];
  recording: RowRecording;
  strings: Strings;
  store: KeybindingsStore;
}) {
  const { t } = strings;
  const live = Boolean(recording.display || recording.held);
  const strokesShown = displayStrokes(live ? recording.display : binding.display);
  const held = strokeCaps(recording.held);
  const groups = [
    ...strokesShown.map((stroke) => ({ caps: strokeCaps(stroke), held: false })),
    ...(held.length ? [{ caps: held, held: true }] : []),
  ];
  const showsSaved =
    recording.confirmed > 0 &&
    !recording.held &&
    (!recording.key || keyMatches(recording.key, { key: binding.key, exact: true }));
  const prompt = recording.prompt;
  let owners = "";
  if (prompt && prompt.conflicts.length > 0) {
    const seenOwners = new Set<string>();
    for (let i = 0; i < prompt.conflicts.length; i += 1) {
      const title = formatCommandTitle(prompt.conflicts[i]!.title);
      if (seenOwners.has(title)) continue;
      seenOwners.add(title);
      owners = owners ? `${owners}, ${title}` : title;
    }
  }
  const scoped = Boolean(prompt?.conflicts.length) && prompt!.conflicts.every((other) => other.takesAll === false);
  const titles: string[] = [];
  if (!prompt && showsSaved && binding.conflicts.length > 0) {
    const conflictIds = new Set(binding.conflicts);
    const seenTitles = new Set<string>();
    for (let i = 0; i < bindings.length; i += 1) {
      const other = bindings[i]!;
      if (other.removed || !conflictIds.has(other.id)) continue;
      const title = formatCommandTitle(other.title);
      if (seenTitles.has(title)) continue;
      seenTitles.add(title);
      titles.push(title);
    }
  }
  const taken = Boolean(prompt || recording.refusal);
  const cleanTitle = formatCommandTitle(binding.title);
  const refusalOwner = recording.refusalOwner ? formatCommandTitle(recording.refusalOwner) : undefined;
  return (
    <Popover
      open
      anchor={anchor}
      label={t("keybindings.page.change")}
      className="keys-recorder"
      initialFocus={false}
      finalFocus={false}
      onOpenChange={(open, details) => {
        if (open) return;
        if (details?.escape) store.stopRecording();
        else store.closeRecording();
      }}
    >
      {recording.confirmed > 0 && (
        <span
          key={recording.confirmed}
          className={taken ? "keys-recorder-light off" : "keys-recorder-light"}
          aria-hidden="true"
        />
      )}
      {recording.warned > 0 && taken && (
        <span key={`warned-${recording.warned}`} className="keys-recorder-light danger" aria-hidden="true" />
      )}
      {prompt ? (
        <output className="keys-recorder-refusal">
          {fill(t("keybindings.page.recorder.alreadyUsedBy"), [
            <strong key="owner" className="keys-recorder-owner">
              {owners}
            </strong>,
          ])}
        </output>
      ) : recording.refusal && refusalOwner ? (
        <output className="keys-recorder-refusal">
          {fill(t("keybindings.page.recorder.alreadyUsedBy"), [
            <strong key="owner" className="keys-recorder-owner">
              {refusalOwner}
            </strong>,
          ])}
        </output>
      ) : recording.refusal ? (
        <output className="keys-recorder-refusal">{recording.refusal}</output>
      ) : (
        !binding.unset &&
        !prompt && (
          <div className="keys-recorder-hint keys-recorder-delete">
            {withKeys(t("keybindings.page.recorder.delete"), ["⌫"])}
          </div>
        )
      )}
      <button
        type="button"
        className={`keys-recorder-keys${live ? " recorded" : ""}${taken ? " refused" : ""}`}
        aria-label={t("keybindings.page.recorder.edit")}
        aria-live="polite"
        onMouseDown={keepFocus}
        onClick={() => void store.restartRecording()}
      >
        {groups.length ? (
          groups.map((group, index) => (
            // oxlint-disable-next-line react/no-array-index-key
            <span key={index} className={`keys-recorder-stroke${group.held ? " held" : ""}`}>
              {group.caps.map((cap) => (
                // key-hint-allow: the recorder's large caps are the keys being pressed live (each pops in as it goes down), an input display, not a shortcut hint.
                <kbd key={cap} className="keys-recorder-cap">
                  {keycapLegend(cap)}
                </kbd>
              ))}
            </span>
          ))
        ) : (
          <span className="keys-placeholder">{t("keybindings.page.pressKeys")}</span>
        )}
      </button>
      {prompt && scoped ? (
        <div className="keys-recorder-hint">
          {fill(t("keybindings.page.recorder.keepsBoth"), [formatCommandTitle(recording.binding.title), owners])}
        </div>
      ) : prompt ? (
        <div className="keys-recorder-hint">{t("keybindings.page.recorder.overwriteOrRecord")}</div>
      ) : recording.refusal && refusalOwner ? (
        <div className="keys-recorder-hint">{recording.refusal}</div>
      ) : (
        !recording.refusal && <div className="keys-recorder-hint">{t("keybindings.page.recorder.edit")}</div>
      )}
      {titles.length > 0 && (
        <output className="keys-recorder-conflict">
          <span className="keys-recorder-conflict-label">
            <Icon name="info" />
            {t("keybindings.page.recorder.conflictsWith")}
          </span>
          <span className="keys-recorder-conflict-list">{titles.join(", ")}</span>
        </output>
      )}
      <div className="keys-recorder-actions">
        <span className="keys-recorder-command">{cleanTitle}</span>
        {prompt ? (
          <span className="keys-recorder-choices">
            <button
              type="button"
              className="keys-recorder-button"
              aria-keyshortcuts="Escape"
              onMouseDown={keepFocus}
              onClick={() => void store.resolveConflict("close")}
            >
              {withKeys(t("keybindings.page.recorder.closeOnly"), [keycapLegend("Esc")])}
            </button>
            <button
              type="button"
              className="keys-recorder-button keys-recorder-overwrite"
              aria-keyshortcuts="Enter"
              onMouseDown={keepFocus}
              onClick={() => void store.resolveConflict("overwrite")}
            >
              {withKeys(t("keybindings.page.recorder.overwrite"), [keycapLegend("↩")])}
            </button>
          </span>
        ) : (
          <button
            type="button"
            className="keys-recorder-button"
            aria-keyshortcuts="Escape Enter"
            onMouseDown={keepFocus}
            onClick={() => store.closeRecording()}
          >
            {withKeys(t("keybindings.page.recorder.close"), [keycapLegend("Esc"), keycapLegend("↩")])}
          </button>
        )}
      </div>
    </Popover>
  );
}

interface RowProps {
  /** Its identity (`model.identity`), which the page tracks focus by. */
  row: string;
  binding: Binding;
  strings: Strings;
  selected: boolean;
  editing: boolean;
  /** Set while this row records its new keys. */
  recording?: RowRecording;
  resettable: boolean;
  groupFirst: boolean;
  groupLast: boolean;
  flat: boolean;
  store: KeybindingsStore;
}

function sourceTone(binding: Pick<Binding, "source" | "removed">): "user" | "ghostty" | "removed" | "app" | "default" {
  if (binding.removed) return "removed";
  if (binding.source === "user") return "user";
  if (binding.source === "ghostty" || binding.source === "ghostty-fallback") return "ghostty";
  if (binding.source === "app") return "app";
  return "default";
}

const BindingRow = memo(function BindingRow({
  row,
  binding,
  strings,
  selected,
  editing,
  recording: rowRecording,
  resettable,
  groupFirst,
  groupLast,
  flat,
  store,
}: RowProps) {
  const { t } = strings;
  const recording = rowRecording !== undefined;
  const shown = binding;
  const hasConflict = binding.conflicts.length > 0 && !binding.removed;
  const tone = sourceTone(binding);
  const showSource = tone !== "default";
  const isGhostty = binding.source === "ghostty" || binding.source === "ghostty-fallback";
  const classes = [
    "keys-row",
    selected && "selected",
    binding.removed && "removed",
    recording && "recording",
    hasConflict && "has-conflict",
    flat && "is-flat",
  ];
  return (
    <div
      role="row"
      className={classes.filter(Boolean).join(" ")}
      aria-selected={selected}
      data-row={row}
      data-group-first={groupFirst ? "" : undefined}
      data-group-last={groupLast ? "" : undefined}
      onClick={() => store.select(row)}
    >
      <div role="gridcell" className="keys-col-command">
        <span className="keys-command-title">{formatCommandTitle(binding.title)}</span>
        {showSource && (
          <>
            <span className="keys-meta-sep" aria-hidden="true">
              ·
            </span>
            <span className={`keys-source-tag keys-source-${tone}`}>
              {isGhostty && !binding.removed && <Icon name="lock" />}
              {t(sourceLabel(binding))}
            </span>
          </>
        )}
        {binding.heldElsewhere && (
          <span className="keys-held-elsewhere" role="note" title={t("keybindings.page.heldElsewhere")}>
            <Icon name="conflict" />
          </span>
        )}
      </div>

      {/* Key cell precedes When in DOM so Tab order stays keys -> when -> actions while CSS grid
          places When before Keys visually (matching Settings V2). */}
      <div role="gridcell" className="keys-col-key">
        {isReadOnly(binding) ? (
          <Keycaps display={binding.display} />
        ) : (
          <button
            type="button"
            className="keys-key-button"
            aria-label={
              binding.display ? `${t("keybindings.page.change")}: ${binding.display}` : t("keybindings.page.change")
            }
            aria-pressed={recording}
            onClick={(event) => {
              event.stopPropagation();
              if (!recording) void store.changeKeybinding(binding);
            }}
          >
            {shown.unset ? (
              <span className="keys-placeholder">{t("keybindings.page.notSet")}</span>
            ) : (
              <Keycaps display={shown.display} />
            )}
          </button>
        )}
        {hasConflict && (
          <button
            type="button"
            className="keys-conflict"
            aria-label={strings.format("keybindings.page.conflicts", String(binding.conflicts.length))}
            // tooltip-allow: an icon and a count; the tooltip says what it counts
            title={strings.format("keybindings.page.conflicts", String(binding.conflicts.length))}
            onClick={(event) => {
              event.stopPropagation();
              store.showSameKeys(binding);
            }}
          >
            <Icon name="conflict" />
            {binding.conflicts.length}
          </button>
        )}
      </div>

      <div role="gridcell" className="keys-col-when">
        {editing ? (
          <input
            className="keys-when-input"
            defaultValue={binding.when ?? ""}
            aria-label={t("keybindings.page.editWhen")}
            ref={editOnMount}
            onClick={(event) => event.stopPropagation()}
            onBlur={() => store.cancelEdit()}
            onKeyDown={(event) => {
              event.stopPropagation();
              if (!plain(event) || composing(event) || event.shiftKey) return;
              if (event.key === "Enter") {
                event.preventDefault();
                void store.commitWhen(binding, event.currentTarget.value);
              } else if (event.key === "Escape") {
                event.preventDefault();
                store.cancelEdit();
              }
            }}
          />
        ) : (
          <button
            type="button"
            className={binding.when ? "keys-when" : "keys-when empty"}
            aria-label={`${t("keybindings.page.editWhen")}${binding.when ? `: ${binding.when}` : ""}`}
            disabled={!canEditWhen(binding)}
            onClick={(event) => {
              event.stopPropagation();
              store.editWhen(binding);
            }}
          >
            {binding.when ?? ""}
          </button>
        )}
      </div>

      <div role="gridcell" className="keys-col-actions">
        <span className="keys-actions">
          {!isReadOnly(binding) && !binding.unset && (
            <button
              type="button"
              className="keys-icon-button keys-remove"
              aria-label={t("keybindings.page.remove")}
              title={t("keybindings.page.remove")}
              onClick={(event) => {
                event.stopPropagation();
                void store.remove(binding);
              }}
            >
              <Icon name="remove" />
            </button>
          )}
          {resettable && (
            <button
              type="button"
              className="keys-icon-button keys-reset"
              aria-label={t("keybindings.page.reset")}
              title={t("keybindings.page.reset")}
              onClick={(event) => {
                event.stopPropagation();
                void store.reset(binding);
              }}
            >
              <Icon name="reset" />
            </button>
          )}
        </span>
      </div>
    </div>
  );
});
