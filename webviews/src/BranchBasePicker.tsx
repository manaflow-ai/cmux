import { memo, useEffect, useId, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { LastKnown } from "./lastKnown";
import { createPortal } from "react-dom";
import { VirtualList } from "./ui/VirtualList";
import "./ui/popupSurface.css";
import { onInterfaceScaleChange } from "./ui/interfaceScale";
import { observeElementResize } from "./ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "./ui/visibleInterval";
import { computePopoverStyle, type PopoverStyle } from "./branchBasePopover";
import { Icon } from "./icons";
import { Spinner } from "./agent-session/acpmux/conversation/Spinner";
import type { DiffViewerLabelResolver, DiffViewerLabelKey } from "./labels";
import type { DiffTransport } from "./diff/transport";
import type { BranchListResult, BranchPickerGroup, BranchPickerRow, SessionOpened } from "./diff/generated/protocol";

/**
 * Searchable, uncapped branch base picker. Renders a heavy toolbar button that
 * opens a command-palette-style popover anchored beneath it. Replaces the capped
 * base `<select>` when the backend supplies `payload.branchPicker` (FROZEN
 * CONTRACT). Selecting a ref navigates to the regenerate URL, which replaces the
 * page; the button only needs to show a transient spinner until that navigation.
 */

export type BranchPickerPayload = {
  repoRoot: string;
  groupId?: string;
  capabilityToken?: string;
  headRef: string;
  currentRef: string;
  currentReason: string;
  confidence: "high" | "low";
  aheadBehind: { ahead: number; behind: number } | null;
  refsURL: string;
  regenerateURLTemplate: string;
};

export function branchPickerStateKey(picker: BranchPickerPayload): string {
  return `${picker.repoRoot}\u0000${picker.capabilityToken ?? ""}\u0000${picker.currentRef}`;
}

/** The refs each repository listed last, for the picker's next mount in this page (the picker
    mounts again for every base it moves to): it draws them at once and lists again behind them. */
const lastRefs = new LastKnown<BranchPickerGroup[]>(8);

/** By repository only: a base change can open a new session with a new capability token, and the
    refs shown are the same repository's. */
function refsCacheKey(picker: BranchPickerPayload): string {
  return picker.repoRoot;
}

/** Last-known groups with the old base's `current` mark dropped: the picker's own `currentRef` marks the base. */
function lastKnownRefs(picker: BranchPickerPayload): BranchPickerGroup[] | null {
  const groups = lastRefs.get(refsCacheKey(picker));
  if (!groups) return null;
  return groups.map((group) => ({
    ...group,
    rows: group.rows.map((row) => (row.current ? { ...row, current: row.ref === picker.currentRef } : row)),
  }));
}

/** Drops every repository's last-known refs (tests). */
export function resetLastKnownRefsForTests(): void {
  lastRefs.clear();
}

// Strip a leading `scheme://host[:port]` so the URL becomes root-relative and
// resolves against the CURRENT document origin. The persisted diff HTML embeds
// `refsURL`/`regenerateURLTemplate` as ABSOLUTE URLs with the HTTP origin
// (`http://127.0.0.1:<port>/...`) that was live when the page was generated.
// After session-restore/app-restart the page is served through the custom
// scheme (`cmux-diff-viewer://<token>/...`) and the HTTP port changes, so the
// embedded absolute URL points at a dead origin. Rebasing to a root-relative
// path makes it resolve correctly under BOTH origins: the HTTP server routes
// `/__cmux_diff_viewer_*` specially regardless of the token path segment, and
// the custom-scheme handler intercepts the same path under the token host.
//
// Uses a string strip rather than `new URL(...)`: the regenerate template
// carries a literal `{ref}` placeholder that URL parsing would percent-encode.
// Only a real `scheme://host` origin is stripped, so an already-relative path
// or a non-origin URL (e.g. the dev mock's `data:` refsURL) passes through
// unchanged.
export function toCurrentOriginRelative(url: string): string {
  return url.replace(/^[a-zA-Z][\w+.-]*:\/\/[^/]*/, "");
}

// A flattened, filtered row paired with its rendered group header. `match`
// carries the fuzzy-match span for bolding while filtering. `raw` marks the
// synthetic "Use <query> (raw)" row.
type FlatRow = {
  row: BranchPickerRow;
  groupId: string;
  groupLabel: string;
  firstInGroup: boolean;
  match: [number, number] | null;
  raw: boolean;
  // Hidden-row count when this is the last rendered row of a group whose tail
  // was capped (empty filter only). Renders a muted "... N more" footer beneath
  // the row; the footer is not selectable and not part of keyboard navigation.
  moreCount: number;
};

/** A drawn row and its 1-based place among every row the groups and query hold, drawn or capped. */
type ListedRow = FlatRow & { place: number };

// Per-group render cap when the filter is empty: huge ref lists (thousands of
// remotes) would jank the popover if every row became DOM. The data is fetched
// once; this only limits rendered rows. Suggested/Worktrees are usually small,
// so they keep a higher cap. Typing switches to a flat, global filter cap.
const EMPTY_FILTER_GROUP_CAP: Record<string, number> = {
  suggested: 50,
  worktrees: 50,
};
const EMPTY_FILTER_DEFAULT_CAP = 8;
const FILTERED_TOTAL_CAP = 50;

const REASON_LABEL_KEY: Record<string, DiffViewerLabelKey> = {
  default: "branchPickerReasonDefault",
  head: "branchPickerReasonHead",
  manual: "branchPickerReasonManual",
  recorded: "branchPickerReasonRecorded",
  upstream: "branchPickerReasonUpstream",
};

const GROUP_LABEL_KEY: Record<string, DiffViewerLabelKey> = {
  suggested: "branchPickerGroupSuggested",
  worktrees: "branchPickerGroupWorktrees",
  branches: "branchPickerGroupBranches",
  remotes: "branchPickerGroupRemotes",
  recent: "branchPickerGroupRecent",
};

export function BranchBasePicker({
  ignoreWhitespace = false,
  label,
  onBranchSessionOpened,
  onNavigate,
  onSelectBranchBase,
  picker,
  transport = null,
}: {
  /** Hide white space applies: the branchChange session leaves white space changes out too. */
  ignoreWhitespace?: boolean;
  label: DiffViewerLabelResolver;
  /** branchChange answered with a new session (page host): the viewer adopts it in place. */
  onBranchSessionOpened?: (session: SessionOpened) => void;
  onNavigate: (url: string) => void;
  onSelectBranchBase?: (baseRef: string) => void;
  picker: BranchPickerPayload;
  transport?: DiffTransport | null;
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [groups, setGroups] = useState<BranchPickerGroup[] | null>(() => lastKnownRefs(picker));
  /** This mount listed the refs once already: a last-known list is read again on the first open only. */
  const listedHere = useRef(false);
  const [loadState, setLoadState] = useState<"idle" | "loading" | "error">("idle");
  const [highlight, setHighlight] = useState(0);
  const [generatingRef, setGeneratingRef] = useState<string | null>(null);
  const [regenerationFailed, setRegenerationFailed] = useState(false);
  // Inline position for the viewport-anchored (position: fixed) popover. Null
  // until the first measurement after open, so the popover is not painted at a
  // stale 0,0 for a frame. Recomputed on open, resize, and ancestor scroll.
  const [popoverStyle, setPopoverStyle] = useState<PopoverStyle | null>(null);

  const containerRef = useRef<HTMLDivElement | null>(null);
  // The popover is portaled to `document.body`, so it is NOT a descendant of
  // `containerRef`. Track its root separately so the outside-click handler keeps
  // the popover open when a click lands inside it (search input, a row).
  const popoverRef = useRef<HTMLDivElement | null>(null);
  const buttonRef = useRef<HTMLButtonElement | null>(null);
  const listboxId = useId();

  // Callback ref: the filter input is rendered only while the popover is open,
  // so it mounts each time the popover opens. Focusing it here gives the same
  // open-time focus as autoFocus without the a11y-flagged autoFocus attribute
  // (noAutofocus) and without a raw useEffect.
  const focusFilterInput = (node: HTMLInputElement | null) => {
    node?.focus();
  };

  // `total` counts the matches the caps leave out too: it is each option's aria-setsize.
  const { rows: flat, total } = buildFlatRows(groups, query, label);
  const clampedHighlight = flat.length === 0 ? 0 : Math.min(highlight, flat.length - 1);
  /** What is highlighted now, read when a quiet refresh swaps the rows under it. */
  const shownRows = useRef({ flat, highlight: clampedHighlight, query });
  // Kept after each commit, not during render: a ref written in render keeps the React Compiler off
  // this component, and then every row gets new props on every render (a hover redrew them all).
  useLayoutEffect(() => {
    shownRows.current = { flat, highlight: clampedHighlight, query };
  });

  const openPopover = () => {
    setOpen(true);
    setQuery("");
    setHighlight(0);
    if (groups == null && loadState !== "loading") {
      setLoadState("loading");
      listedHere.current = true;
      loadRefs(picker, transport)
        .then((response) => {
          lastRefs.set(refsCacheKey(picker), response.groups);
          setGroups(response.groups);
          setLoadState("idle");
        })
        .catch((error) => {
          console.warn("cmux diff branch picker refs load failed", error);
          setLoadState("error");
        });
    } else if (groups != null && !listedHere.current) {
      // Last-known refs are on screen: list again quietly and swap the answer in.
      listedHere.current = true;
      loadRefs(picker, transport)
        .then((response) => {
          lastRefs.set(refsCacheKey(picker), response.groups);
          // Keep the highlight on the same ref: the refreshed rows can sit at other indexes.
          const shown = shownRows.current;
          const was = shown.flat[shown.highlight];
          const next = buildFlatRows(response.groups, shown.query, label).rows;
          const same = (entry: FlatRow) => !!was && entry.raw === was.raw && entry.row.ref === was.row.ref;
          const inGroup = next.findIndex((entry) => same(entry) && entry.groupId === was?.groupId);
          const index = inGroup >= 0 ? inGroup : next.findIndex(same);
          setGroups(response.groups);
          setHighlight(index >= 0 ? index : 0);
        })
        .catch((error) => console.warn("cmux diff branch picker refs refresh failed", error));
    }
  };

  const closePopover = () => {
    setOpen(false);
    buttonRef.current?.focus();
  };

  const selectRef = (ref: string) => {
    const trimmed = ref.trim();
    if (trimmed === "") {
      return;
    }
    if (trimmed === picker.currentRef) {
      closePopover();
      setGeneratingRef(null);
      return;
    }
    setGeneratingRef(trimmed);
    setRegenerationFailed(false);
    setOpen(false);
    if (onSelectBranchBase) {
      onSelectBranchBase(trimmed);
      setGeneratingRef(null);
      return;
    }
    if (transport && picker.groupId && picker.capabilityToken) {
      transport
        .request({
          method: "branchChange",
          params: {
            groupId: picker.groupId,
            repoRoot: picker.repoRoot,
            baseRef: trimmed,
            capabilityToken: picker.capabilityToken,
            ...(ignoreWhitespace ? { ignoreWhitespace: true } : {}),
          },
        })
        .then((result) => {
          // The page host opens a new branch session against the chosen base, and the viewer
          // switches to it in place; the classic host answers with a page to navigate to.
          if (result.type === "sessionOpened" && onBranchSessionOpened) {
            setGeneratingRef(null);
            onBranchSessionOpened(result.value);
            return;
          }
          if (result.type !== "navigation") {
            throw new Error(`branch change answered ${result.type}`);
          }
          onNavigate(result.value.url);
        })
        .catch((error) => {
          console.warn("cmux diff branch picker regeneration failed", error);
          setGeneratingRef(null);
          setRegenerationFailed(true);
          setLoadState("idle");
          setQuery("");
          setHighlight(0);
          // Reopen the cached picker. Its callback-ref focuses the filter input,
          // while the localized error explains why navigation did not happen.
          setOpen(true);
        });
      return;
    }
    onNavigate(toCurrentOriginRelative(picker.regenerateURLTemplate).replace("{ref}", encodeURIComponent(trimmed)));
  };

  // Outside-click dismissal while open. Isolated to one effect with a narrow
  // contract; keyboard nav inside the popover is handled on the input. Because
  // the popover is portaled to `document.body` it is not inside `containerRef`,
  // so a click inside it would otherwise read as "outside" and close it; keep it
  // open when the target is inside EITHER the picker cell or the portaled popover.
  useEffect(() => {
    if (!open) {
      return;
    }
    const onPointerDown = (event: MouseEvent) => {
      if (!(event.target instanceof Node)) {
        return;
      }
      const target = event.target;
      if (containerRef.current?.contains(target) || popoverRef.current?.contains(target)) {
        return;
      }
      setOpen(false);
    };
    document.addEventListener("mousedown", onPointerDown);
    return () => document.removeEventListener("mousedown", onPointerDown);
  }, [open]);

  // Viewport-anchor the popover while open. The popover is `position: fixed` and
  // portaled to `document.body`, so it escapes `.toolbar-left`'s container-query
  // containing block and `overflow-x: clip` and renders fully over the diff
  // content. One effect gated on
  // `open`: it positions under the Base button, clamped to the viewport (shift
  // left if it would overrun the right edge, flip above if there is more room
  // there, cap max-height to the chosen side), and recomputes on resize and
  // ancestor scroll so it stays glued to the moving button. All listeners are
  // removed on close/unmount.
  useLayoutEffect(() => {
    if (!open) {
      setPopoverStyle(null);
      return;
    }
    const anchor = buttonRef.current;
    if (!anchor) return;
    const doc = anchor.ownerDocument;
    let active = true;
    let pending = false;
    const readRect = (fromObserver: boolean): DOMRect | undefined => {
      if (isPageHidden(doc)) {
        pending = true;
        return undefined;
      }
      pending = false;
      const button = buttonRef.current;
      if (!button) return undefined;
      const rect = button.getBoundingClientRect();
      if (fromObserver && rect.width <= 0 && rect.height <= 0) return undefined;
      return rect;
    };
    const applyRect = (rect: DOMRect | undefined) => {
      if (!active || !rect) return;
      // Scrolling the list inside the popover reaches this capture listener too: the same place
      // keeps the same style object, so the popover and its rows do not render again for it.
      setPopoverStyle((previous) => {
        if (previous && rect.width === 0 && rect.height === 0) return previous;
        const next = computePopoverStyle(rect);
        return previous && samePopoverStyle(previous, next) ? previous : next;
      });
    };
    const reposition = () => applyRect(readRect(false));
    let frame = 0;
    const scheduleReposition = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (frame) return;
      frame = window.requestAnimationFrame(() => {
        frame = 0;
        reposition();
      });
    };
    const onScroll = (event: Event) => {
      const button = buttonRef.current;
      if (!button) return;
      const target = event.target;
      // Only a scroller containing the Base button moves it; scrolling the popover's own branch
      // list or unrelated diff panes cannot move the anchor.
      if (target instanceof Node && !target.contains(button)) return;
      scheduleReposition();
    };
    reposition();
    const stopResize = observeElementResize(anchor, () => {
      const rect = readRect(true);
      if (!rect) return;
      return () => applyRect(rect);
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        reposition();
      }
    }, doc);
    window.addEventListener("resize", scheduleReposition, { passive: true });
    // Capture phase so scrolling ANY ancestor (not just window) repositions it.
    window.addEventListener("scroll", onScroll, { capture: true, passive: true });
    // Text Size changes the popover's width and gaps (branchBasePopover.ts) without a resize.
    const stopScale = onInterfaceScaleChange(reposition);
    return () => {
      active = false;
      if (frame) window.cancelAnimationFrame(frame);
      stopResize();
      stopVisibility();
      stopScale();
      window.removeEventListener("resize", scheduleReposition);
      window.removeEventListener("scroll", onScroll, true);
    };
  }, [open]);

  const onInputKeyDown = (event: React.KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Escape") {
      event.preventDefault();
      closePopover();
      return;
    }
    if (event.key === "ArrowDown") {
      event.preventDefault();
      if (flat.length > 0) {
        setHighlight((value) => (value + 1) % flat.length);
      }
      return;
    }
    if (event.key === "ArrowUp") {
      event.preventDefault();
      if (flat.length > 0) {
        setHighlight((value) => (value - 1 + flat.length) % flat.length);
      }
      return;
    }
    if (event.key === "Enter") {
      event.preventDefault();
      const target = flat[clampedHighlight];
      if (target) {
        selectRef(target.row.ref);
      }
      return;
    }
  };

  const buttonText = generatingRef != null ? label("branchPickerGenerating").replace("{ref}", generatingRef) : null;

  return (
    <div id="base-picker" ref={containerRef}>
      <button
        ref={buttonRef}
        id="base-picker-button"
        type="button"
        className="base-picker-button"
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-controls={open ? listboxId : undefined}
        aria-label={label("branchPickerOpen")}
        data-generating={generatingRef != null ? "true" : "false"}
        disabled={generatingRef != null}
        onClick={() => (open ? setOpen(false) : openPopover())}
      >
        {generatingRef != null ? (
          <>
            <Spinner loading size={12} className="base-picker-spinner" />
            <span className="base-picker-text">{buttonText}</span>
          </>
        ) : (
          <BranchBaseButtonLabel picker={picker} />
        )}
      </button>
      {open && popoverStyle
        ? createPortal(
            <div
              ref={popoverRef}
              className="base-picker-popover ui-popup ui-glass"
              // "results": it opens on "Loading" and the branches (the answer to the typed filter)
              // arrive with no input to the popup (ui/popupSettle.ts).
              data-popup-settle="results"
              // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
              role="dialog"
              aria-label={label("branchPickerOpen")}
              style={popoverStyle}
            >
              <div className="base-picker-search">
                <Icon name="search" />
                <input
                  ref={focusFilterInput}
                  type="text"
                  className="base-picker-input"
                  placeholder={label("branchPickerFilterPlaceholder")}
                  aria-label={label("branchPickerFilterPlaceholder")}
                  aria-controls={listboxId}
                  aria-activedescendant={flat[clampedHighlight] ? rowDomId(listboxId, clampedHighlight) : undefined}
                  value={query}
                  onChange={(event) => {
                    setQuery(event.currentTarget.value);
                    setHighlight(0);
                  }}
                  onKeyDown={onInputKeyDown}
                />
              </div>
              {regenerationFailed ? (
                <output className="base-picker-status base-picker-status-error">
                  {label("branchPickerGenerateFailed")}
                </output>
              ) : null}
              {/* Searchable command-palette listbox; a native select/datalist cannot
              render grouped rows with secondaries, pills, and matched bolding. Only the
              rows near the viewport are in the DOM, plus the highlighted one. */}
              {loadState !== "loading" && flat.length > 0 ? (
                <>
                  {loadState === "error" ? (
                    <div className="base-picker-status base-picker-status-error">{label("branchPickerLoadFailed")}</div>
                  ) : null}
                  <VirtualList
                    id={listboxId}
                    className="base-picker-list"
                    label={label("branchPickerOpen")}
                    fade
                    measureRows
                    count={flat.length}
                    estimateSize={estimateRowSize}
                    activeIndex={clampedHighlight}
                    renderRow={(index, style, measure) => {
                      const entry = flat[index]!;
                      return (
                        <BranchPickerListRow
                          // Stable identity key: groupId + ref. A ref is unique within a
                          // group, and the groupId prefix disambiguates the same ref
                          // appearing in two groups (e.g. Suggested vs Worktrees), so the
                          // key survives filter rebuilds (no array-index key).
                          key={`${entry.groupId}:${entry.row.ref}`}
                          index={index}
                          count={total}
                          listboxId={listboxId}
                          current={entry.row.current === true || entry.row.ref === picker.currentRef}
                          entry={entry}
                          label={label}
                          selected={index === clampedHighlight}
                          onHover={setHighlight}
                          onSelect={selectRef}
                          style={style}
                          measure={measure}
                        />
                      );
                    }}
                  />
                </>
              ) : (
                <div
                  id={listboxId}
                  className="base-picker-list"
                  // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
                  role="listbox"
                  aria-label={label("branchPickerOpen")}
                >
                  {loadState === "error" ? (
                    <div className="base-picker-status base-picker-status-error">{label("branchPickerLoadFailed")}</div>
                  ) : null}
                  {loadState === "loading" ? (
                    <div className="base-picker-status">{label("branchPickerLoading")}</div>
                  ) : loadState === "error" ? null : (
                    <div className="base-picker-status">{label("branchPickerNoMatches")}</div>
                  )}
                </div>
              )}
            </div>,
            document.body,
          )
        : null}
    </div>
  );
}

function BranchBaseButtonLabel({ picker }: { picker: BranchPickerPayload }) {
  const low = picker.confidence === "low";
  const reason = `${low ? "~" : ""}${picker.currentReason}`;
  const aheadBehind = picker.aheadBehind;
  return (
    <span className="base-picker-label">
      {/* Head side: read-only context. It ellipsizes BEFORE the base ref (it has
          a smaller min-width floor and lower priority), but stays visible while
          space allows. The arrow points head -> base. */}
      <span className="base-picker-head">{picker.headRef}</span>
      <Icon name="arrow" />
      <span className="base-picker-ref">{picker.currentRef}</span>
      {/* Secondaries live in their own flex group that absorbs all the shrink
          (high flex-shrink + overflow:hidden), so as the toolbar narrows the
          ahead/behind clips first, then the reason, and the ref is only forced
          to ellipsize once this group has fully collapsed. Keeps the base ref
          the last token to truncate regardless of font or panel width. */}
      {picker.currentReason || aheadBehind ? (
        <span className="base-picker-meta">
          {picker.currentReason ? (
            <span className={low ? "base-picker-reason base-picker-reason-low" : "base-picker-reason"}>({reason})</span>
          ) : null}
          {aheadBehind ? (
            <span className="base-picker-aheadbehind">
              +{aheadBehind.ahead} -{aheadBehind.behind}
            </span>
          ) : null}
        </span>
      ) : null}
      <Icon name="chevronDown" />
    </span>
  );
}

/** A row's height before it is measured: one 28 px option, plus a header or a "more" footer. */
function estimateRowSize(): number {
  return 28;
}

function samePopoverStyle(a: PopoverStyle, b: PopoverStyle): boolean {
  return a.top === b.top && a.bottom === b.bottom && a.left === b.left && a.maxHeight === b.maxHeight;
}

/** One windowed row: it takes the row's index and handlers that take the index or ref, so a row
    renders again only when its own entry, highlight or place changes. */
const BranchPickerListRow = memo(function BranchPickerListRow({
  count,
  current,
  entry,
  index,
  label,
  listboxId,
  measure,
  onHover,
  onSelect,
  selected,
  style,
}: {
  /** Every row the groups and query hold, past the caps: the options' aria-setsize. */
  count: number;
  current: boolean;
  entry: ListedRow;
  index: number;
  label: DiffViewerLabelResolver;
  listboxId: string;
  measure?: (element: Element | null) => void;
  onHover: (index: number) => void;
  onSelect: (ref: string) => void;
  selected: boolean;
  style: CSSProperties;
}) {
  return (
    // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- the group header, option and footer of one entry.
    <div ref={measure} data-index={index} style={style} role="presentation">
      <BranchPickerRowView
        current={current}
        domId={rowDomId(listboxId, index)}
        entry={entry}
        label={label}
        posInSet={entry.place}
        setSize={count}
        onHover={() => onHover(index)}
        onSelect={() => onSelect(entry.row.ref)}
        selected={selected}
      />
    </div>
  );
});

export function BranchPickerRowView({
  current,
  domId,
  entry,
  label,
  onHover,
  onSelect,
  posInSet,
  selected,
  setSize,
}: {
  /** The active base: marked with a check, as the reference picker does. */
  current: boolean;
  domId: string;
  entry: FlatRow;
  label: DiffViewerLabelResolver;
  onHover: () => void;
  onSelect: () => void;
  /** The option's place among all entries, when the list draws only some of them. */
  posInSet?: number;
  selected: boolean;
  setSize?: number;
}) {
  const { row } = entry;
  // Prefer the backend's localized `secondary` (e.g. the localized reason label
  // for Suggested rows) over the raw English `reason` contract tag so non-English
  // diff viewers don't show "fork point" / "created from" verbatim.
  // Reason tags the sidecar sends itself (`manual`, `default`, `recorded`, `upstream`,
  // `head` for the checked-out branch) have their own labels.
  const reasonKey = row.reason ? REASON_LABEL_KEY[row.reason] : undefined;
  // A worktree reads as its folder's name; the whole path shows on hover.
  const worktreeName = row.worktreeDir?.replace(/\/+$/, "").split("/").pop() || row.worktreeDir;
  const secondary = row.secondary ?? worktreeName ?? (reasonKey ? label(reasonKey) : row.reason) ?? "";
  return (
    <>
      {entry.firstInGroup ? (
        <div className="base-picker-group-header" role="presentation">
          {entry.groupLabel}
        </div>
      ) : null}
      {/* Virtual-focus listbox option: focus stays on the search input and is
          tracked via aria-activedescendant, so the option is not tab-focusable.
          A native <option> cannot host the row layout / matched-substring bolding. */}
      <div
        id={domId}
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
        role="option"
        tabIndex={-1}
        aria-selected={selected}
        aria-posinset={posInSet}
        aria-setsize={setSize}
        aria-current={current || undefined}
        className={selected ? "base-picker-row base-picker-row-selected" : "base-picker-row"}
        onMouseMove={onHover}
        onMouseDown={(event) => {
          // Keep input focus; select on click without blurring the field.
          event.preventDefault();
          onSelect();
        }}
      >
        <span className="base-picker-row-icon">
          <Icon name={row.worktreeDir ? "worktree" : "branch"} />
        </span>
        <span className="base-picker-row-primary">
          {entry.raw ? label("branchPickerUseRaw").replace("{ref}", row.ref) : renderMatched(row.label, entry.match)}
        </span>
        {secondary ? <span className="base-picker-row-secondary">{secondary}</span> : null}
        <span className="base-picker-row-check">{current ? <Icon name="check" /> : null}</span>
      </div>
      {entry.moreCount > 0 ? (
        <div className="base-picker-more" role="presentation">
          {label("branchPickerMore").replace("{count}", String(entry.moreCount))}
        </div>
      ) : null}
    </>
  );
}

function rowDomId(listboxId: string, index: number): string {
  return `${listboxId}-row-${index}`;
}

function renderMatched(text: string, match: [number, number] | null) {
  if (!match) {
    return text;
  }
  const [start, end] = match;
  return (
    <>
      {text.slice(0, start)}
      <strong>{text.slice(start, end)}</strong>
      {text.slice(end)}
    </>
  );
}

// Flatten groups into a render list. While filtering, fuzzy-match each row's
// primary label across all groups, drop non-matches, and compute the matched
// span for bolding. A synthetic raw row is prepended when the query matches no
// row. Empty groups are omitted (no header) per LOCKED DECISIONS. `total` is every row the groups
// and query hold, the ones the caps leave out too, and each row's `place` is among them: a screen
// reader hears the whole set's size (aria-setsize), not the capped rows'.
export function buildFlatRows(
  groups: BranchPickerGroup[] | null,
  query: string,
  label: DiffViewerLabelResolver,
): { rows: ListedRow[]; total: number } {
  const trimmed = query.trim();
  const result: ListedRow[] = [];
  let total = 0;

  if (groups && trimmed === "") {
    // Empty filter: render each group up to its cap, then a "... N more" footer
    // on the last visible row of any group whose tail was dropped.
    for (const group of groups) {
      const groupLabel = resolveGroupLabel(group, label);
      const cap = EMPTY_FILTER_GROUP_CAP[group.id] ?? EMPTY_FILTER_DEFAULT_CAP;
      const visible = group.rows.slice(0, cap);
      const hidden = group.rows.length - visible.length;
      visible.forEach((row, index) => {
        result.push({
          row,
          groupId: group.id,
          groupLabel,
          firstInGroup: index === 0,
          match: null,
          raw: false,
          moreCount: index === visible.length - 1 ? hidden : 0,
          place: total + index + 1,
        });
      });
      total += group.rows.length;
    }
  } else if (groups) {
    // Filtering: match across ALL rows of every group, then cap the total
    // rendered set so a query that matches thousands of rows stays cheap.
    // Matching goes on past the cap only to count the matches.
    for (const group of groups) {
      const groupLabel = resolveGroupLabel(group, label);
      let firstInGroup = true;
      for (const row of group.rows) {
        const match = fuzzyMatchSpan(row.label, trimmed);
        if (match == null) {
          continue;
        }
        total += 1;
        if (result.length >= FILTERED_TOTAL_CAP) {
          continue;
        }
        result.push({
          row,
          groupId: group.id,
          groupLabel,
          firstInGroup,
          match,
          raw: false,
          moreCount: 0,
          place: total,
        });
        firstInGroup = false;
      }
    }
  }

  // Raw ref escape hatch: when a non-empty query matches nothing, offer it as a
  // top synthetic row that selects the typed value verbatim.
  if (trimmed !== "" && total === 0) {
    total = 1;
    result.unshift({
      row: { ref: trimmed, label: trimmed },
      groupId: "__raw",
      groupLabel: "",
      firstInGroup: false,
      match: null,
      raw: true,
      moreCount: 0,
      place: 1,
    });
  }
  return { rows: result, total };
}

function resolveGroupLabel(group: BranchPickerGroup, label: DiffViewerLabelResolver): string {
  const key = GROUP_LABEL_KEY[group.id];
  if (key) {
    return label(key);
  }
  return group.label || group.id;
}

// Subsequence fuzzy match (case-insensitive). Returns the [start, end) span of
// the first contiguous run that begins the match, used only for bolding; any
// subsequence hit qualifies the row. Returns null on no match.
function fuzzyMatchSpan(text: string, query: string): [number, number] | null {
  const haystack = text.toLowerCase();
  const needle = query.toLowerCase();
  const contiguous = haystack.indexOf(needle);
  if (contiguous >= 0) {
    return [contiguous, contiguous + needle.length];
  }
  // Subsequence fallback: every needle char appears in order.
  let queryIndex = 0;
  let firstHit = -1;
  for (let textIndex = 0; textIndex < haystack.length && queryIndex < needle.length; textIndex += 1) {
    if (haystack[textIndex] === needle[queryIndex]) {
      if (firstHit < 0) {
        firstHit = textIndex;
      }
      queryIndex += 1;
    }
  }
  if (queryIndex < needle.length) {
    return null;
  }
  // Bold only the first matched char for subsequence hits (cheap, readable).
  return firstHit >= 0 ? [firstHit, firstHit + 1] : null;
}

async function fetchRefs(refsURL: string): Promise<BranchListResult> {
  const response = await fetch(refsURL, { cache: "no-store" });
  if (!response.ok) {
    throw new Error(`refs request failed (${response.status})`);
  }
  const data = (await response.json()) as BranchListResult;
  if (!data || !Array.isArray(data.groups)) {
    throw new Error("refs response missing groups");
  }
  return data;
}

async function loadRefs(picker: BranchPickerPayload, transport: DiffTransport | null): Promise<BranchListResult> {
  if (transport && picker.capabilityToken) {
    const result = await transport.request({
      method: "branchList",
      params: {
        repoRoot: picker.repoRoot,
        capabilityToken: picker.capabilityToken,
        selectedBase: picker.currentRef,
      },
    });
    if (result.type !== "branches") {
      throw new Error("branch list response missing groups");
    }
    if (!Array.isArray(result.value.groups)) {
      throw new Error("branch list response missing groups");
    }
    return result.value;
  }
  return fetchRefs(toCurrentOriginRelative(picker.refsURL));
}
