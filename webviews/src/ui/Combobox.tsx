// A text field with suggestions over Base UI Autocomplete (popup listbox under the field). The caller
// computes suggestions (possibly async) from `onQuery`. Return submits the highlighted suggestion or
// the typed text, Tab completes, Escape cancels; Base UI owns the combobox role,
// aria-activedescendant and arrows.
//
// A list of more than COMBOBOX_VIRTUAL_AFTER scrolling rows mounts only rows near the scroller's
// viewport (VirtualRows), with or without pinned actions or `virtualRows`, so thousands of rows cost
// as much as a menu's worth. Rows are memoized ComboboxOption with stable handlers and style, so a
// caller's re-render re-renders only changed rows.
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent,
  type ReactNode,
  type RefObject,
  memo,
} from "react";
import { Autocomplete } from "@base-ui/react/autocomplete";
import { useVirtualizer, type Virtualizer, defaultRangeExtractor, type Range } from "@tanstack/react-virtual";
import { insertSortedUnique } from "./virtualRange";
import { usePopupHost, usePortalContainer } from "./UiProvider";
import { useEscapingPopup } from "./popupHost";
import { cx } from "./cx";
import { useScrollEdges } from "./scrollEdges";
import { ScrollArea } from "./ScrollArea";
import { virtualRowStyle } from "./VirtualList";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";
import { useNativePopup, type NativePopupDescription } from "./nativePopup";
import type { NativePopupEvent } from "./popupProtocol";
import { popupAction, popupActionByValue, popupSearchId } from "./popupDescriptors";
import { watchPress } from "./pressRelease";
import "./popupSurface.css";

type BaseUIKeyEvent = KeyboardEvent<HTMLInputElement> & { preventBaseUIHandler?: () => void };

/** Up to this many scrolling rows all mount; past it only those near the viewport. */
export const COMBOBOX_VIRTUAL_AFTER = 50;
/** Row height before one is measured, absent `virtualRows.estimate`. */
const ESTIMATED_ROW_PX = 28;

export interface ComboboxProps {
  /** The field's text when it opens. */
  defaultValue?: string;
  suggestions: readonly string[];
  /** Actions that stay put while other suggestions scroll: below the field, or with
   * `pinnedPlacement: "bottom"` under the list (arrows reach them after the last row). */
  pinnedSuggestions?: readonly string[];
  pinnedPlacement?: "top" | "bottom";
  /** A line in the list's place ("nothing here yet"): with `pinnedSuggestions`, after the scrolling
   * rows and before bottom-pinned actions; otherwise after the list. Not a row: arrows never reach it.
   * With `pinnedSuggestions` it sits inside the listbox in a `role="presentation"` wrapper, so only
   * non-interactive text (no buttons, links, live regions). The `native` popup does not draw it. */
  listEnd?: ReactNode;
  onQuery(value: string): void;
  /** Return: the highlighted suggestion, else the text. */
  onSubmit(value: string): void;
  /** Escape, or focus leaving the field. */
  onCancel(): void;
  label: string;
  placeholder?: string;
  readOnly?: boolean;
  inputClassName?: string;
  /** Content alongside the field, inside the search row. */
  inputRow?: { className: string; start: ReactNode };
  listClassName?: string;
  itemClassName?: string;
  inputRef?: React.Ref<HTMLInputElement>;
  /** Render suggestions in place (inside a popover) instead of a popup. */
  inline?: boolean;
  /** With `inline`: the list keeps its tallest height while mounted (until window resize), so
   * narrowing never resizes the popover or moves a field above it under the caret (cx-6k6cg).
   * For lists with no empty-state message after them. */
  keepHeight?: boolean;
  /** Keep a multi-control panel open when focus moves to its buttons. */
  cancelOnBlur?: boolean;
  /** Disabled rows stay visible but cannot be highlighted or submitted. */
  isItemDisabled?(value: string): boolean;
  /** true: first row highlights while filtering; "always": also before typing. */
  autoHighlight?: boolean | "always";
  /** Handle a shortcut while the Base UI input has focus. `preventDefault` skips the Combobox's own
   * handling; `preventBaseUIHandler` also skips Base UI's (Return clicking the highlighted row). */
  onCommand?(event: BaseUIKeyEvent): void;
  /** Base UI root class when field and list are laid out together. */
  rootClassName?: string;
  /** A row's content (e.g. name over path); default: the suggestion text. The row still submits
   * its suggestion string. */
  renderItem?(value: string): ReactNode;
  /** A rich row's accessible name; identity stays the suggestion string. */
  itemLabel?(value: string): string | undefined;
  /** The committed choice, distinct from the keyboard highlight. */
  isItemCurrent?(value: string): boolean;
  /** Readable Tab completion for opaque-key suggestions. */
  completionText?(value: string): string;
  /** Set false to let Tab move focus on. */
  completeOnTab?: boolean;
  /** The highlighted suggestion changed (undefined: none). `by` says whether arrow keys ("keyboard")
   * or the pointer moved it, so callers can treat a passing pointer as less deliberate. */
  onHighlight?(value: string | undefined, by: "keyboard" | "pointer" | "none"): void;
  /** Only scrolling rows near the viewport are in the DOM (TanStack Virtual over the list's scroller),
   * so thousands of rows (Projects picker, Leo 2026-11-04: "opening the project picker lags like stuff
   * since we have so many") open in a frame. With `pinnedSuggestions` it windows at any length;
   * without, past COMBOBOX_VIRTUAL_AFTER rows. `estimate` is a row's pre-measure height in px
   * (default 28). `sizeKey` differs whenever a row's outer size can change without its border box (a
   * heading drawn in the margin): a changed `sizeKey` remounts and re-measures the row, and sizes are
   * never reused across values. */
  virtualRows?: { estimate: number; sizeKey?(item: string): string };
  /** Line shown with no suggestions ("No matches"). It is Base UI's live Empty part
   * (`role="status"`, polite), so screen readers hear it as the list empties. */
  empty?: ReactNode;
  emptyClassName?: string;
  /** Declarative native rows. When the host is available the web list is not mounted. */
  native?: {
    model: NativePopupDescription;
    anchor?: () => HTMLElement | null;
    onEvent?(event: NativePopupEvent): void;
    onDismiss?(): void;
  };
}

export function Combobox({
  defaultValue = "",
  suggestions,
  pinnedSuggestions,
  pinnedPlacement = "top",
  listEnd,
  onQuery,
  onSubmit,
  onCancel,
  label,
  placeholder,
  readOnly,
  inputClassName,
  inputRow,
  listClassName,
  itemClassName,
  inputRef,
  inline = false,
  keepHeight = false,
  cancelOnBlur = true,
  isItemDisabled,
  autoHighlight = false,
  onCommand,
  rootClassName,
  renderItem,
  itemLabel,
  isItemCurrent,
  completionText,
  completeOnTab = true,
  onHighlight,
  native,
  virtualRows,
  empty,
  emptyClassName,
}: ComboboxProps) {
  const container = usePortalContainer();
  // A popup list with no room above or below its field: past the window's edge (popupHost.ts).
  // The field keeps focus; highlight is Base UI's data-highlighted.
  const host = usePopupHost();
  const [field, setField] = useState<HTMLInputElement | null>(null);
  const [popup, setPopup] = useState<HTMLElement | null>(null);
  const [value, setValue] = useState(defaultValue);
  const [nativeSessionOpen, setNativeSessionOpen] = useState(true);
  const nativeModel: NativePopupDescription | undefined = native && {
    ...native.model,
    search: {
      ...(native.model.search ?? {
        id: popupSearchId(native.model),
        placeholder: placeholder ?? label,
      }),
      value,
      submitOnReturn: true,
      autoHighlight:
        autoHighlight === "always" ? ("always" as const) : autoHighlight ? ("first" as const) : ("none" as const),
    },
  };
  const cancel = () => {
    if (native) setNativeSessionOpen(false);
    onCancel();
  };
  const nativePopup = useNativePopup({
    open:
      native !== undefined &&
      nativeSessionOpen &&
      (inline || suggestions.length > 0) &&
      (native.anchor !== undefined || field !== null),
    model: nativeModel ?? { side: "bottom", align: "start", width: 0, rows: [] },
    anchor: native?.anchor ?? (() => field),
    onEvent: (event) => {
      const action = nativeModel && popupAction(nativeModel, event.id);
      // Suggestions carry an explicit domain value; auxiliary action IDs are protocol identities and may
      // spell the same word without selecting that suggestion.
      const suggestion = action?.value;
      const query = nativeModel?.search;
      if (event.type === "submit") {
        if (!query?.submitOnReturn || query.disabled || event.value === undefined) return;
        if (action && (suggestion === undefined || !suggestions.includes(suggestion))) {
          // Search owns Return in the native host. A selected auxiliary action still activates via the same
          // pick callback as its pointer counterpart.
          native?.onEvent?.({ ...event, type: "pick", value: undefined, reason: undefined });
          if (!action.keepOpen) setNativeSessionOpen(false);
          return;
        }
        native?.onEvent?.(event);
        if (event.id !== undefined && (suggestion === undefined || !enabledSuggestions.includes(suggestion))) return;
        submit(resolveSubmission(event.value, suggestion, event.reason === "keyboard" || event.reason === "pointer"));
        return;
      }
      native?.onEvent?.(event);
      if (event.type === "pick" && action && !action.keepOpen) setNativeSessionOpen(false);
      if (
        (event.type === "search" || event.type === "change") &&
        query &&
        !query.disabled &&
        event.id === query.id &&
        event.value !== undefined
      )
        changeQuery(event.value);
      else if (suggestion !== undefined && suggestions.includes(suggestion) && !isItemDisabled?.(suggestion)) {
        if (event.type === "pick") {
          onSubmit(suggestion);
        } else if (event.type === "highlight") {
          highlightedRef.current = suggestion;
          deliberatelyHighlighted.current = event.reason !== "none";
          onHighlight?.(
            suggestion,
            event.reason === "keyboard" ? "keyboard" : event.reason === "none" ? "none" : "pointer",
          );
        }
      } else if (event.type === "highlight" && event.id === undefined) {
        highlightedRef.current = undefined;
        deliberatelyHighlighted.current = false;
        onHighlight?.(undefined, "none");
      }
    },
    onDismiss: () => {
      native?.onDismiss?.();
      cancel();
    },
  });
  const attachField = useCallback(
    (node: HTMLInputElement | null) => {
      if (typeof inputRef === "function") inputRef(node);
      else if (inputRef) inputRef.current = node;
      if (host) setField(node);
    },
    [host, inputRef],
  );
  useEscapingPopup(inline ? null : host, popup, () => field, {
    side: "bottom",
    align: "start",
    gap: 2,
    kind: "list",
    active: "[data-highlighted]",
    pick: "click",
    shell: "parent",
  });
  // Only Return and Tab read the highlight, so it is a ref, not state: highlight changes (every row
  // the pointer crosses) must not re-render the list. Base UI marks the row (data-highlighted).
  const highlightedRef = useRef<string | undefined>(undefined);
  const completionRef = useRef<{ text: string; key: string } | undefined>(undefined);
  const pressActivatedRef = useRef<string | undefined>(undefined);
  const listRef = useRef<HTMLDivElement>(null);
  const pressingList = useRef(false);
  useEffect(() => {
    // Native scrollbar presses may blur the input with no relatedTarget; treat them as inside the list,
    // like an option press. A real outside press or Tab still closes it. The press ends on pointerup or
    // pointercancel, window blur, or a move with no button down (released where the page never heard).
    let stopPress: (() => void) | undefined;
    const end = () => {
      stopPress?.();
      stopPress = undefined;
      pressingList.current = false;
    };
    const press = (event: PointerEvent) => {
      end();
      pressingList.current = !!listRef.current?.contains(event.target as Node);
      if (pressingList.current) stopPress = watchPress(document, { end });
    };
    document.addEventListener("pointerdown", press, true);
    document.addEventListener("keydown", end, true);
    return () => {
      document.removeEventListener("pointerdown", press, true);
      document.removeEventListener("keydown", end, true);
      stopPress?.();
    };
  }, []);
  const keep = inline && keepHeight;
  const [tallest, setTallest] = useState(0);
  useLayoutEffect(() => {
    if (!keep) return;
    const node = listRef.current;
    if (!node) return;
    const doc = node.ownerDocument;
    const measureTallest = () => {
      const current = listRef.current;
      if (!current || isPageHidden(doc)) return false;
      const height = current.getBoundingClientRect().height;
      if (height > tallest + 0.5) setTallest(height);
      return true;
    };
    if (measureTallest()) return;
    let done = false;
    let stop = () => {};
    const replay = () => {
      if (done || isPageHidden(doc)) return;
      done = true;
      stop();
      measureTallest();
    };
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) replay();
    }, doc);
    if (!isPageHidden(doc)) replay();
    return () => {
      done = true;
      stop();
    };
  }, [keep, suggestions, tallest]);
  // A resized window may cap the list lower (max-height from the room left): measure again.
  useLayoutEffect(() => {
    if (!keep) return;
    const reset = () => setTallest(0);
    window.addEventListener("resize", reset, { passive: true });
    return () => window.removeEventListener("resize", reset);
  }, [keep]);
  const held = keep && tallest > 0;
  const hasPinned = Boolean(pinnedSuggestions?.length);
  const edges = useScrollEdges();
  const pinnedEdges = useScrollEdges();
  const deliberatelyHighlighted = useRef(false);
  const virtualizer = useRef<Virtualizer<HTMLElement, Element> | null>(null);
  // The row the arrows moved to stays mounted in the commit that highlights it, before the scroll
  // into view, so aria-activedescendant never names a missing row.
  const [keyboardIndex, setKeyboardIndex] = useState(-1);
  // Whether the list has opened on its current row (or the person typed first, moving the list).
  const revealedCurrent = useRef(false);
  const changeQuery = (next: string) => {
    revealedCurrent.current = true;
    if (native) setNativeSessionOpen(true);
    // Base UI resets a plain list's scroller on typing; a virtualized one is ours to reset.
    if (virtualized) virtualizer.current?.scrollToOffset(0);
    if (completionRef.current?.text !== next) completionRef.current = undefined;
    deliberatelyHighlighted.current = false;
    setKeyboardIndex(-1);
    update(next);
  };
  // Base UI highlights item zero even for an empty query. Put destinations first in its collection;
  // pinned actions stay visually fixed above the scrolling results. Partition suggestions in one
  // memoized pass instead of five linear filters on every render.
  const { enabledSuggestions, scrollingCount, disabledSuggestions, pinnedSet, pinnedIndices } = useMemo(() => {
    const nextPinnedSet = new Set(pinnedSuggestions);
    const scrolling: string[] = [];
    const pinnedEnabled: string[] = [];
    const disabled: string[] = [];
    for (let i = 0; i < suggestions.length; i += 1) {
      const item = suggestions[i]!;
      const isPinned = hasPinned && nextPinnedSet.has(item);
      if (isItemDisabled?.(item)) {
        if (!isPinned) disabled.push(item);
      } else if (isPinned) {
        pinnedEnabled.push(item);
      } else {
        scrolling.push(item);
      }
    }
    const enabled = hasPinned ? scrolling.concat(pinnedEnabled) : scrolling;
    const nextPinnedIndices = new Map<string, number>();
    if (hasPinned) {
      for (let i = 0; i < pinnedEnabled.length; i += 1) {
        nextPinnedIndices.set(pinnedEnabled[i]!, scrolling.length + i);
      }
    }
    return {
      enabledSuggestions: enabled,
      scrollingCount: scrolling.length,
      disabledSuggestions: disabled,
      pinnedSet: nextPinnedSet,
      pinnedIndices: nextPinnedIndices,
    };
  }, [suggestions, pinnedSuggestions, hasPinned, isItemDisabled]);
  const scrollingRows = hasPinned ? scrollingCount : enabledSuggestions.length;
  // Once windowed, a list stays windowed while mounted: narrowing and re-widening must not rebuild
  // the window and re-measure per key. A list opening long windows at first render; one growing past
  // the bound switches on then.
  const [windowing, setWindowing] = useState(() => scrollingCount > COMBOBOX_VIRTUAL_AFTER);
  if (!windowing && scrollingCount > COMBOBOX_VIRTUAL_AFTER) setWindowing(true);
  const virtualized = virtualRows !== undefined || windowing || scrollingCount > COMBOBOX_VIRTUAL_AFTER;
  const hasScroller = hasPinned || virtualized;
  const attachList = useCallback(
    (node: HTMLDivElement | null) => {
      listRef.current = node;
      edges(hasScroller ? null : node);
    },
    [edges, hasScroller],
  );
  // The list opens scrolled to its current row, not its top (Leo, 2026-11-12, on the theme picker:
  // "shouldn't the opened thing be jumped already to the proper place?"). Once per mount, when the
  // current row first renders (suggestions may arrive late); the highlight stays where it was, so a
  // previewing picker previews nothing until the person moves. A list that always highlights its
  // first row stays at its top: Return must never pick a row scrolled out of sight.
  useLayoutEffect(() => {
    if (revealedCurrent.current || !isItemCurrent || autoHighlight === "always") return;
    const index = enabledSuggestions.findIndex((item) => isItemCurrent(item));
    if (index < 0) return;
    let stopReveal = () => {};
    const runReveal = () => {
      if (revealedCurrent.current) return;
      if (virtualized) {
        revealedCurrent.current = true;
        if (index < scrollingRows) virtualizer.current?.scrollToIndex(index, { align: "center" });
        return;
      }
      const list = listRef.current;
      const row = list?.querySelector<HTMLElement>('[aria-current="true"]');
      if (!list || !row) return;
      revealedCurrent.current = true;
      stopReveal = revealRow(row, list);
    };
    const doc = listRef.current?.ownerDocument ?? document;
    if (!isPageHidden(doc)) {
      runReveal();
      return () => stopReveal();
    }
    let done = false;
    let stop = () => {};
    const replay = () => {
      if (done || isPageHidden(doc)) return;
      done = true;
      stop();
      runReveal();
    };
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) replay();
    }, doc);
    if (!isPageHidden(doc)) replay();
    return () => {
      done = true;
      stop();
      stopReveal();
    };
  }, [enabledSuggestions, isItemCurrent, autoHighlight, virtualized, scrollingRows]);
  const update = (next: string) => {
    setValue(next);
    onQuery(next);
  };
  const submit = (next: string) => {
    if (isItemDisabled?.(next)) return;
    if (native && !popupActionByValue(native.model, next)?.keepOpen) setNativeSessionOpen(false);
    onSubmit(next);
  };
  const resolveSubmission = (typed: string, highlighted: string | undefined, deliberate: boolean) => {
    const completed = completionRef.current;
    const completedKey =
      completed?.text === typed && completed.key && enabledSuggestions.includes(completed.key)
        ? completed.key
        : undefined;
    const matchingCurrent =
      completed?.text === typed ? enabledSuggestions.find((item) => completionText?.(item) === typed) : undefined;
    // An unmatched query must not submit an automatically highlighted pinned action.
    const active = highlighted && enabledSuggestions.includes(highlighted) ? highlighted : undefined;
    const selected =
      typed.trim() && hasPinned && active && pinnedSuggestions?.includes(active) && !deliberate ? undefined : active;
    const firstMatch =
      !active && typed.trim() && hasPinned
        ? enabledSuggestions.find((item) => !pinnedSuggestions?.includes(item))
        : undefined;
    return selected ?? completedKey ?? matchingCurrent ?? firstMatch ?? typed;
  };
  const onKeyDown = (event: BaseUIKeyEvent) => {
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    onCommand?.(event);
    if (event.defaultPrevented) return;
    const plainArrow =
      !event.metaKey &&
      !event.ctrlKey &&
      !event.altKey &&
      !event.shiftKey &&
      (event.key === "ArrowDown" || event.key === "ArrowUp");
    const emacsNav =
      event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey && (event.key === "n" || event.key === "p");
    if (native && (plainArrow || emacsNav)) setNativeSessionOpen(true);
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const typed = event.currentTarget.value;
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      event.preventBaseUIHandler?.();
      submit(resolveSubmission(typed, highlightedRef.current, deliberatelyHighlighted.current));
    } else if (event.key === "Escape" && !event.shiftKey) {
      event.preventDefault();
      event.stopPropagation();
      event.preventBaseUIHandler?.();
      cancel();
    } else if (event.key === "Tab" && completeOnTab && !event.shiftKey && enabledSuggestions.length) {
      const highlighted = highlightedRef.current;
      const next = highlighted && enabledSuggestions.includes(highlighted) ? highlighted : enabledSuggestions[0]!;
      const completed = completionText?.(next) ?? next;
      if (typed === completed) return;
      event.preventDefault();
      event.preventBaseUIHandler?.();
      completionRef.current = { text: completed, key: next };
      update(completed);
    }
  };
  const renderItemContent = (item: string) => (renderItem ? renderItem(item) : item);
  // Row handlers are stable so memoized rows skip re-render; they read the latest `submit` and
  // `isItemDisabled` when run.
  const latest = useRef({ submit, isItemDisabled });
  useLayoutEffect(() => {
    latest.current = { submit, isItemDisabled };
  });
  const pressStart = useCallback(() => {
    // A new gesture cannot inherit a press whose click was cancelled outside.
    pressActivatedRef.current = undefined;
  }, []);
  const press = useCallback((item: string, event: React.MouseEvent) => {
    if (event.button !== 0) {
      pressActivatedRef.current = undefined;
      return;
    }
    if (latest.current.isItemDisabled?.(item)) return;
    event.preventDefault();
    pressActivatedRef.current = item;
    latest.current.submit(item);
  }, []);
  const click = useCallback((item: string, event: React.MouseEvent) => {
    // A real mouse click follows the primary press and must not submit twice. Keyboard and synthetic
    // detail=0 clicks stay independent even if a press was cancelled outside.
    const pressed = pressActivatedRef.current;
    pressActivatedRef.current = undefined;
    if (pressed === item && event.detail > 0) return;
    // Base UI cancels pointerdown to keep input focus, so browsers omit the compatibility mousedown:
    // a primary click must also activate on its own.
    if (event.button === 0) latest.current.submit(item);
  }, []);
  const renderOption = (item: string, index = enabledSuggestions.indexOf(item), placed?: VirtualPlacement) => (
    <ComboboxOption
      key={placed?.key ?? item}
      item={item}
      index={index}
      measure={placed?.ref}
      start={placed?.start}
      setSize={placed?.count}
      label={itemLabel?.(item)}
      current={isItemCurrent?.(item) ?? false}
      className={itemClassName}
      element={hasScroller || virtualized ? "div" : "li"}
      renderItem={renderItem}
      onPressStart={pressStart}
      onPress={press}
      onClick={click}
    />
  );
  const renderDisabledOption = (item: string, Tag: "div" | "li") => (
    // Disabled options stay out of Base UI's focus and selection collection.
    <Tag
      key={item}
      // A listbox option is not an HTML select option.
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
      role="option"
      aria-disabled="true"
      aria-label={itemLabel?.(item)}
      aria-current={isItemCurrent?.(item) ? true : undefined}
      aria-selected="false"
      data-disabled
      className={cx("ui-combobox-item", itemClassName)}
    >
      {renderItemContent(item)}
    </Tag>
  );
  // Keep disabled rows in display order; index only keyboard-selectable rows.
  const renderUnpinnedRows = () => {
    let enabledIndex = 0;
    return suggestions.map((item) =>
      isItemDisabled?.(item) ? renderDisabledOption(item, "li") : renderOption(item, enabledIndex++),
    );
  };
  const pinnedRows = (
    <div ref={pinnedEdges} className="ui-combobox-pinned ui-scroll-edge-fade" data-placement={pinnedPlacement}>
      {pinnedSuggestions?.map((item) =>
        isItemDisabled?.(item) ? renderDisabledOption(item, "div") : renderOption(item, pinnedIndices.get(item) ?? -1),
      )}
    </div>
  );
  const list = (
    <Autocomplete.List
      ref={attachList}
      className={cx(
        "ui-combobox-list",
        !hasScroller && "ui-scroll-edge-fade",
        hasScroller ? "ui-combobox-pinned-list" : listClassName,
      )}
      render={hasScroller || virtualized ? <div /> : <ul />}
      hidden={suggestions.length === 0 && !held}
      aria-hidden={held && suggestions.length === 0 ? true : undefined}
      style={held ? { minHeight: tallest, boxSizing: "border-box" } : undefined}
    >
      {hasPinned && pinnedPlacement === "top" && pinnedRows}
      {hasScroller ? (
        <ScrollArea fade className={cx("ui-combobox-scroll", listClassName)} viewportClassName="ui-combobox-viewport">
          {virtualized ? (
            <VirtualRows
              items={enabledSuggestions}
              count={scrollingCount}
              estimate={virtualRows?.estimate ?? ESTIMATED_ROW_PX}
              sizeKey={virtualRows?.sizeKey}
              keep={keyboardIndex}
              virtualizerRef={virtualizer}
              render={renderOption}
            />
          ) : (
            <Autocomplete.Collection>
              {(item) => (pinnedSet.has(item) ? null : renderOption(item))}
            </Autocomplete.Collection>
          )}
        </ScrollArea>
      ) : virtualized ? (
        <VirtualRows
          items={enabledSuggestions}
          count={enabledSuggestions.length}
          estimate={ESTIMATED_ROW_PX}
          keep={keyboardIndex}
          virtualizerRef={virtualizer}
          render={renderOption}
        />
      ) : (
        renderUnpinnedRows()
      )}
      {hasPinned && listEnd !== undefined && (
        // Inside the listbox, between scrolling and pinned options: plain text, no role.
        <div role="presentation" className="ui-combobox-list-end">
          {listEnd}
        </div>
      )}
      {hasPinned && pinnedPlacement === "bottom" && pinnedRows}
      {(hasScroller || virtualized) && disabledSuggestions.map((item) => renderDisabledOption(item, "div"))}
    </Autocomplete.List>
  );
  // With no pinned actions there is nothing to keep it over: it follows the list.
  const listed =
    hasPinned || listEnd === undefined ? (
      list
    ) : (
      <>
        {list}
        {listEnd}
      </>
    );
  const nativeOnly = nativePopup.available && native !== undefined;
  const input = (
    <Autocomplete.Input
      ref={attachField}
      className={cx("ui-field", inputClassName)}
      aria-label={label}
      placeholder={placeholder}
      readOnly={readOnly}
      spellCheck={false}
      onPointerDown={() => {
        if (native) setNativeSessionOpen(true);
      }}
      onKeyDown={onKeyDown}
      // A press on a suggestion keeps focus in the field (Base UI items are not focusable).
      onBlur={(event) => {
        if (cancelOnBlur && !pressingList.current && !listRef.current?.contains(event.relatedTarget as Node | null))
          cancel();
      }}
    />
  );
  const root = (
    <Autocomplete.Root
      items={enabledSuggestions as string[]}
      filter={null}
      value={value}
      onValueChange={changeQuery}
      open={(!nativeOnly || nativeSessionOpen) && (inline || enabledSuggestions.length > 0)}
      inline={inline}
      autoHighlight={autoHighlight}
      virtualized={virtualized}
      onItemHighlighted={(item, details) => {
        // An arrow-reached virtualized row may be unmounted: scroll it into view (pinned actions are never
        // in the scroller). Auto-highlight on typing (`details.reason === "none"`, index 0) is already at
        // the top of the reset scroller, so skipping setKeyboardIndex avoids a redundant full-list commit
        // on every keystroke.
        if (
          virtualized &&
          details.reason !== "pointer" &&
          details.index >= 0 &&
          details.index < scrollingRows &&
          (details.reason === "keyboard" || details.index > 0)
        ) {
          const index = details.index;
          setKeyboardIndex(index);
          queueMicrotask(() => virtualizer.current?.scrollToIndex(index, { align: "auto" }));
        }
        highlightedRef.current = item as string | undefined;
        if (details.reason === "keyboard" || details.reason === "pointer") deliberatelyHighlighted.current = true;
        onHighlight?.(item as string | undefined, details.reason);
      }}
    >
      {inputRow ? (
        <div className={inputRow.className}>
          {inputRow.start}
          {input}
        </div>
      ) : (
        input
      )}
      {!nativeOnly &&
        (inline ? (
          listed
        ) : (
          <Autocomplete.Portal container={container}>
            <Autocomplete.Positioner className="ui-positioner" sideOffset={2} align="start">
              <Autocomplete.Popup
                ref={host ? setPopup : undefined}
                className="ui-popup ui-glass ui-combobox-popup"
                // Its whole box answers what is typed (popupSettle.ts).
                data-popup-settle="results"
                data-host-glass="menu"
                data-host-glass-cover=""
              >
                {listed}
              </Autocomplete.Popup>
            </Autocomplete.Positioner>
          </Autocomplete.Portal>
        ))}
      {empty !== undefined && (
        // Mounted as long as the field, so the live region exists before text arrives; Base UI renders
        // children only while no item is left.
        <Autocomplete.Empty className={cx("ui-combobox-empty", emptyClassName)}>
          {suggestions.length === 0 ? empty : null}
        </Autocomplete.Empty>
      )}
    </Autocomplete.Root>
  );
  return rootClassName ? <div className={rootClassName}>{root}</div> : root;
}

/// Centers `row` in the nearest scroller between it and `list` (the list, or a pinned list's
/// ScrollArea viewport) unless wholly in view. Only that scroller moves, not the page
/// (`scrollIntoView` scrolls every ancestor). A popup laid out after this commit has no height:
/// retry on the next frames.
const pendingRevealRowCancel = new WeakMap<HTMLElement, () => void>();

export function revealRow(row: HTMLElement, list: HTMLElement, framesLeft = 3): () => void {
  pendingRevealRowCancel.get(list)?.();
  pendingRevealRowCancel.delete(list);
  const cancelCurrent = () => {
    pendingRevealRowCancel.get(list)?.();
    pendingRevealRowCancel.delete(list);
  };
  const doc = row.ownerDocument;
  if (isPageHidden(doc)) {
    let done = false;
    let stop = () => {};
    const clear = () => {
      if (done) return;
      done = true;
      stop();
      if (pendingRevealRowCancel.get(list) === clear) pendingRevealRowCancel.delete(list);
    };
    const replay = () => {
      if (done || isPageHidden(doc)) return;
      clear();
      if (row.isConnected && list.isConnected) revealRow(row, list, framesLeft);
    };
    pendingRevealRowCancel.set(list, clear);
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) replay();
    }, doc);
    if (!isPageHidden(doc)) replay();
    return cancelCurrent;
  }
  let scroller: HTMLElement | null = row.parentElement;
  while (scroller && scroller !== list && scroller.scrollHeight <= scroller.clientHeight) {
    scroller = scroller.parentElement;
  }
  if (!scroller) return cancelCurrent;
  if (scroller.clientHeight === 0) {
    if (framesLeft > 0) {
      const view = doc?.defaultView;
      const raf =
        view?.requestAnimationFrame ??
        (typeof requestAnimationFrame === "function" ? requestAnimationFrame : undefined);
      const caf =
        view?.cancelAnimationFrame ?? (typeof cancelAnimationFrame === "function" ? cancelAnimationFrame : undefined);
      if (raf) {
        let frameId = 0;
        let stopVis = () => {};
        let done = false;
        const clear = () => {
          if (done) return;
          done = true;
          if (frameId) {
            caf?.(frameId);
            frameId = 0;
          }
          stopVis();
          if (pendingRevealRowCancel.get(list) === clear) pendingRevealRowCancel.delete(list);
        };
        pendingRevealRowCancel.set(list, clear);
        stopVis = onPageVisibilityChange((hidden) => {
          if (!hidden || done) return;
          clear();
          if (row.isConnected && list.isConnected) revealRow(row, list, framesLeft);
        }, doc);
        frameId = raf(() => {
          frameId = 0;
          clear();
          if (row.isConnected && list.isConnected) revealRow(row, list, framesLeft - 1);
        });
      }
    }
    return cancelCurrent;
  }
  const view = scroller.getBoundingClientRect();
  const box = row.getBoundingClientRect();
  if (box.top >= view.top && box.bottom <= view.bottom) return cancelCurrent;
  scroller.scrollTop += box.top - view.top - (scroller.clientHeight - box.height) / 2;
  return cancelCurrent;
}

/// Scrolling rows of a virtualized list: only rows near the scroller's viewport mount, each at its
/// measured offset in a spacer of the full list's height, so scroller, thumb and popover size match
/// a fully mounted list. The scroller is the nearest scrolling ancestor (pinned ScrollArea viewport,
/// list, or popup). The first frame lays out a menu's worth of rows before measuring, so it never
/// opens empty.
function VirtualRows({
  items,
  count,
  estimate,
  sizeKey,
  keep,
  virtualizerRef,
  render,
}: {
  items: readonly string[];
  count: number;
  estimate: number;
  sizeKey?(item: string): string;
  /** A row kept mounted wherever the list scrolls (the keyboard highlight); -1 for none. */
  keep: number;
  virtualizerRef: RefObject<Virtualizer<HTMLElement, Element> | null>;
  render(item: string, index: number, placed: VirtualPlacement): ReactNode;
}) {
  const spacer = useRef<HTMLDivElement | null>(null);
  // The virtualizer caches sizes by item (with `sizeKey`, item plus size key, so a row gaining or
  // losing a heading never gets the other state's size). Index keys would give a shifted row the
  // leaving row's size.
  const getItemKey = useCallback(
    (index: number) => virtualRowKey(items[index] ?? String(index), sizeKey),
    [items, sizeKey],
  );
  const scroller = useRef<HTMLElement | null>(null);
  // Unmounted rows are sized as the first measured one (theme row height and interface scale), so
  // list height and end scroll position hold as rows mount.
  const [rowHeight, setRowHeight] = useState<number | undefined>(undefined);
  const measured = useRef(false);
  const virtualizer = useVirtualizer<HTMLElement, Element>({
    count,
    getScrollElement: () => {
      if (!scroller.current?.isConnected) scroller.current = spacer.current ? scrollingAncestor(spacer.current) : null;
      return scroller.current;
    },
    estimateSize: () => rowHeight ?? estimate,
    overscan: 8,
    initialRect: { width: 320, height: 400 },
    getItemKey,
    // A row's slot is its border box plus vertical margins: the row sits at the slot start and its
    // margin-top pushes it down (a heading in that margin); the border box alone would cover the next
    // row. A size answered from cache (no resize entry) was measured here and holds the margins.
    // The border box is fractional: the library rounds it (30.8 px at scale 1.1 becomes 31, growing the
    // list a pixel every five rows).
    measureElement: (element, entry, instance) => {
      // A remounted row (scrolled back, menu reopened) has no resize entry: its slot is the one measured
      // here before, margins included. The library's border-box-only answer would let a heading-in-margin
      // row cover the next row (#46018).
      const cached = entry
        ? undefined
        : instance.itemSizeCache.get(instance.options.getItemKey(instance.indexFromElement(element)));
      return virtualRowSlot(cached, () => {
        const style = element.ownerDocument.defaultView?.getComputedStyle(element);
        return virtualRowSize(
          entry?.borderBoxSize?.[0]?.blockSize ?? element.getBoundingClientRect().height,
          style?.marginTop ?? "",
          style?.marginBottom ?? "",
        );
      });
    },
    rangeExtractor: (range: Range) => {
      const indexes = defaultRangeExtractor(range);
      insertSortedUnique(indexes, keep, count - 1);
      return indexes;
    },
  });
  virtualizerRef.current = virtualizer;
  useLayoutEffect(() => {
    if (rowHeight !== undefined) virtualizer.measure();
  }, [rowHeight, virtualizer]);
  useLayoutEffect(() => {
    const el = spacer.current;
    if (!el) return;
    const doc = el.ownerDocument;
    return onPageVisibilityChange((hidden) => {
      if (hidden || measured.current) return;
      const first = spacer.current?.firstElementChild;
      if (!first) return;
      const height = first.getBoundingClientRect().height;
      if (height > 0) {
        measured.current = true;
        if (Math.abs(height - estimate) > 0.01) setRowHeight(height);
      }
      virtualizer.measure();
    }, doc);
  }, [estimate, virtualizer]);
  // Stable while mounted, so learning the row height does not re-render every row.
  const measure = useCallback(
    (node: Element | null) => {
      if (node && !measured.current && !isPageHidden(node.ownerDocument)) {
        const height = node.getBoundingClientRect().height;
        if (height > 0) {
          measured.current = true;
          if (Math.abs(height - estimate) > 0.01) setRowHeight(height);
        }
      }
      virtualizer.measureElement(node);
    },
    [virtualizer, estimate],
  );
  // A DOM with no layout (jsdom) has no viewport or resize to wait for: list every row, as an
  // unvirtualized list would; nothing paints there.
  const rows = noLayout()
    ? Array.from({ length: count }, (_, index) => ({ index, start: index * estimate }))
    : virtualizer.getVirtualItems();
  return (
    <div
      ref={spacer}
      role="presentation"
      style={{ position: "relative", width: "100%", height: virtualizer.getTotalSize() }}
    >
      {rows.map((row) => {
        const item = items[row.index];
        // A row whose size key changes is a new element: its ref measures it again.
        return item === undefined
          ? null
          : render(item, row.index, { ref: measure, start: row.start, count, key: virtualRowKey(item, sizeKey) });
      })}
    </div>
  );
}

/// Where VirtualRows puts a row: measuring ref, offset, list length, React key.
type VirtualPlacement = { ref: (node: Element | null) => void; start: number; count: number; key: string };

/// A virtual row's identity (React key and size cache key): the item, or with `sizeKey` item plus
/// size key, so each outer size is its own row.
export function virtualRowKey(item: string, sizeKey?: (item: string) => string): string {
  return sizeKey ? `${item}\u0001${sizeKey(item)}` : item;
}

/// A virtual row's slot on ref attach: the size measured here before (margins included), else a
/// fresh measure. Never the library's bare border box for a seen row.
export function virtualRowSlot(cached: number | undefined, measure: () => number): number {
  return cached ?? measure();
}

/// A virtual row's slot height: border-box height plus computed vertical margins (CSS px strings
/// like "20px"), fractional. An unparseable value counts as 0, so the size is never NaN.
export function virtualRowSize(borderBox: number, marginTop: string, marginBottom: string): number {
  const px = (value: number) => (Number.isFinite(value) ? value : 0);
  return px(borderBox) + px(Number.parseFloat(marginTop)) + px(Number.parseFloat(marginBottom));
}

/// Nearest vertically scrolling ancestor of `node`: a pinned list's ScrollArea viewport first, else the document scroller.
function scrollingAncestor(node: HTMLElement): HTMLElement | null {
  const viewport = node.closest<HTMLElement>(".ui-combobox-viewport");
  if (viewport) return viewport;
  for (let parent = node.parentElement; parent; parent = parent.parentElement) {
    const overflow = getComputedStyle(parent).overflowY;
    if (overflow === "auto" || overflow === "scroll" || overflow === "overlay") return parent;
  }
  return node.ownerDocument.scrollingElement as HTMLElement | null;
}

interface ComboboxOptionProps {
  item: string;
  index: number;
  /** Virtualized row: measuring ref, offset, list length. */
  measure?: (node: Element | null) => void;
  start?: number;
  setSize?: number;
  label?: string;
  current: boolean;
  className?: string;
  element: "div" | "li";
  renderItem?(value: string): ReactNode;
  onPressStart(): void;
  onPress(item: string, event: React.MouseEvent): void;
  onClick(item: string, event: React.MouseEvent): void;
}

/// One suggestion row, memoized so only its own props re-render it (Base UI marks the highlighted row via its store).
const ComboboxOption = memo(function ComboboxOption({
  item,
  index,
  measure,
  start,
  setSize,
  label,
  current,
  className,
  element,
  renderItem,
  onPressStart,
  onPress,
  onClick,
}: ComboboxOptionProps) {
  const placed = start !== undefined;
  return (
    <Autocomplete.Item
      index={index}
      value={item}
      {...(placed
        ? {
            ref: measure,
            "data-index": index,
            "aria-posinset": index + 1,
            "aria-setsize": setSize,
            style: virtualRowStyle(start, undefined),
          }
        : {})}
      aria-label={label}
      aria-current={current ? true : undefined}
      className={cx("ui-combobox-item", className)}
      render={element === "div" ? <div /> : <li />}
      onPointerDownCapture={onPressStart}
      onMouseDown={(event) => onPress(item, event)}
      onClick={(event) => onClick(item, event)}
    >
      {renderItem ? renderItem(item) : item}
    </Autocomplete.Item>
  );
});

/// Read at render, not import: tests install their DOM's `navigator` after modules load.
const noLayout = () => typeof navigator !== "undefined" && navigator.userAgent.includes("jsdom");
