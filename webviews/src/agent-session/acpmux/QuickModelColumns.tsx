// The model button's menu as columns (Lucas 2026-11-03, the omni picker's "Col · Profile"), left to
// right in the order choices narrow: harness rail (Starred, then each model family), the family's
// models, then the shown model's settings (effort levels, Fast).
//
// Architecture:
// - When closed, only the lightweight trigger button (and AddAccountDialog if active) is mounted.
// - When open, <ColumnsPopoverSession> mounts with a single pure reducer (model-picker/pickerSession.ts)
//   keyed by stable ModelKey (`family\0id`) and a single discriminated PickOverride union.
// - Each column is its own compound component (HarnessRail, ModelListColumn, ModelSettingsColumn,
//   AccountCardCorner); layout measurement lives in usePickerLayout.ts; no imperative FLIP transforms.
import React, { useCallback, useContext, useLayoutEffect, useMemo, useRef, useState, useReducer } from "react";
import { Button } from "../../ui/Button";
import { focusRoute } from "../../ui/focusRoute";
import type { ListCommand } from "../../ui/keyStyle";
import { useOpenSide } from "../../ui/openSide";
import { Popover } from "../../ui/Popover";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { isMousePress } from "../../ui/pressRelease";
import { asPlainKey, useListKeys } from "../../ui/useListKeys";
import { RESIZE_HANDLE_PROPS } from "../../scrollers";
import { openModelSettings } from "./links";
import { SearchIcon } from "./ComposerPickers";
import { modelIdName } from "./defaultChoice";
import { HarnessUpdatesSection } from "./HarnessUpdates";
import { useT } from "./i18n";
import { droppedOrder, orderTabs, setModelPickerOrder, useModelPickerOrder } from "./modelPickerOrder";
import { heldRanks, inHeldOrder, mergedLadder } from "./pickerHeldOrder";
import { OnNewTab } from "./newTabComposer";
import { QuickModelMenu } from "./QuickModelMenu";
import {
  familyTabs,
  heldTab,
  leadRoute,
  searchGroups,
  twinRows,
  useAccountList,
  type QuickFamily,
  type QuickMenu,
  type QuickModel,
} from "./quickModelMenuModel";
import { AccountCardCorner, type AccountListHandle } from "./model-picker/AccountCardPopover";
import { HarnessRail } from "./model-picker/HarnessRail";
import { ModelListColumn } from "./model-picker/ModelListColumn";
import { ModelSettingsColumn } from "./model-picker/ModelSettingsColumn";
import {
  createInitialSessionState,
  isModelChosen,
  isModelHeld,
  isModelRunning,
  modelKeyOf,
  pickerSessionReducer,
  resolveHighlightIndex,
  resolveLevelsForModel,
  resolveShownSettings,
  resolveTuneIndex,
  sessionLevelsOf,
  stepModelKey,
  stepTuneKey,
  tuneKeyOf,
  typedKey,
  withoutChoice,
  type Column,
  type ShownSettings,
  type TuneRow,
} from "./model-picker/pickerSession";
import { usePickerLayout } from "./model-picker/usePickerLayout";
import "./quickModelColumns.css";

/// The Starred tab's id when the picker sends none (nothing starred yet).
const STARRED_TAB = "\u0000starred";

type QuickSurfaceProps = React.ComponentProps<typeof QuickModelMenu>;
type ColumnsMenu = QuickMenu & { families: NonNullable<QuickMenu["families"]> };

/// Truncated-label span wired into `ui/titleTooltips.ts` (`data-tooltip-instant` shows cut names with no delay).
function InstantTitleSpan({
  className,
  title,
  instant,
  children,
}: {
  className: string;
  title: string;
  instant?: boolean;
  children: React.ReactNode;
}) {
  return (
    // tooltip-allow: cut model name / note / installer detail shown in full by ui/titleTooltips.ts.
    <span className={className} title={title} data-tooltip-instant={instant ? "" : undefined}>
      {children}
    </span>
  );
}

<<<<<<< ours
const CheckIcon = () => (
  <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
    <path
      d="M2.5 6.2 5 8.6l4.6-5.2"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
    />
  </svg>
);

const PlusIcon = () => (
  <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
    <path d="M6 2v8M2 6h8" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
  </svg>
);

/// Marks a scrolling column with `data-fade-top`/`data-fade-bottom` for edges with more rows past them,
/// so CSS fades that edge.
function markFades(list: HTMLElement) {
  const more = list.scrollHeight - list.clientHeight > 1;
  list.toggleAttribute("data-fade-top", more && list.scrollTop > 1);
  list.toggleAttribute("data-fade-bottom", more && list.scrollTop + list.clientHeight < list.scrollHeight - 1);
}

/// Keeps the rail's highlighted tab in view as the keyboard moves it. The models column keeps its own
/// (ModelRowWindow), from the rows' heights, not the row's drawn place: a row gliding up from far below
/// scrolled the list down to its old place and it stayed there (Lucas 2026-11-25, a search for "pi").
/// The effect returns nothing: Chromium's scroll methods return a Promise (Chrome 158, CEF 159), and React
/// calls a returned value as the effect's cleanup. The Promise threw on the next tab or on unmount, and the
/// pane's boundary reloaded the page (a New Tab Send unmounts the picker).
function useRowInView(list: React.RefObject<HTMLDivElement | null>, key: unknown) {
  useLayoutEffect(() => {
    list.current?.querySelector<HTMLElement>("[data-hl]")?.scrollIntoView?.({ block: "nearest" });
  }, [list, key]);
}

type QuickSurfaceProps = React.ComponentProps<typeof QuickModelMenu>;

/// The model button's menu: columns where it has a rail, else the list menu. A chat on the Chief (which
/// picks its own model) keeps the columns, its tab saying so (Lucas 2026-11-25: a click on Chief "takes
/// you back to the other design").
/// A model row's identity, as its `data-flip` names it.
const rowKey = (model: QuickModel) => `${model.family}\u0000${model.id}`;

=======
/// The model button's menu: columns where it has a rail, else the list menu.
>>>>>>> theirs
export function QuickModelColumns(props: QuickSurfaceProps) {
  const { families } = props.menu;
  if (!families) return <QuickModelMenu {...props} />;
  return <ColumnsShell {...props} menu={{ ...props.menu, families }} />;
}

function setRefCurrent<T>(ref: React.RefObject<T>, value: T) {
  ref.current = value;
}

/// Plain helper so React Compiler does not misclassify `QuickMenu.current` / `QuickFamilies.current` /
/// `QuickEffort.current` (domain string fields, not React refs) as ref reads during render.
function readCurrent(value: { current?: string } | undefined): string | undefined {
  return value?.current;
}

/// Always-mounted outer shell: owns only the trigger chip, focus-return on close, and cached accounts.
/// Does zero catalog/layout/observer work while closed.
function ColumnsShell({
  open,
  onOpenChange,
  trigger,
  chip,
  menu,
  children,
}: QuickSurfaceProps & { menu: ColumnsMenu }) {
  const newTab = useContext(OnNewTab);
  const { open: sideOpen, setOpen: setSideOpen, side } = useOpenSide(trigger, newTab ? "bottom" : "top", 280);
  if (sideOpen !== open) setSideOpen(open);

  const buttonRef = useRef<HTMLButtonElement | null>(null);
  const [chipElement, setChipElement] = useState<HTMLButtonElement | null>(null);
  const hasPendingPickRef = useRef(false);
  const opensRef = useRef(0);
  useLayoutEffect(() => {
    if (open) {
      opensRef.current += 1;
      hasPendingPickRef.current = false;
    }
  }, [open]);

  const returnToChip = useCallback(() => {
    const chipNode = buttonRef.current ?? trigger.current;
    const closedAt = opensRef.current;
    const doc = chipNode?.ownerDocument;
    const view = doc?.defaultView;
    if (!chipNode || !doc || !view) return;
    const frame = (run: () => void) =>
      typeof view.requestAnimationFrame === "function" ? view.requestAnimationFrame(run) : view.setTimeout(run, 0);
    frame(() =>
      frame(() => {
        if (opensRef.current !== closedAt) return;
        const active = doc.activeElement;
        if (!active || active === doc.body || active.closest(".acpmux-cols")) {
          focusRoute(chipNode, "person", "model menu closed by keyboard: return to chip", { preventScroll: true });
        }
      }),
    );
  }, [trigger]);

  /// `back`: a key closed the menu (Escape, Return, a digit), so focus returns to the chip unless a pick landed.
  const finish = useCallback(
    (next: boolean, back = false) => {
      if (!next && !hasPendingPickRef.current && back) returnToChip();
      onOpenChange(next);
    },
    [onOpenChange, returnToChip],
  );

  const press = usePopoverTrigger(open, finish);
  const account = menu.ownModel ? undefined : menu.account;
  // Kept in the always-mounted shell so cached accounts, `picked`, and `switchFailed` survive close/reopen.
  // Does zero work while `open === false` (quickModelMenuModel.ts).
  const accounts = useAccountList(open, account);
<<<<<<< ours

  const [tab, setTab] = useState(families.current);
  const [query, setQuery] = useState("");
  const [col, setCol] = useState<Column>(1);
  // The rail's focus ring shows only when arrows moved there, never after a click on a tab.
  const [railKeys, setRailKeys] = useState(false);
  // The model whose settings show: the arrows' or pointer's row, by list index.
  const [modelHl, setModelHl] = useState(-1);
  const [tuneHl, setTuneHl] = useState(0);
  // Return runs the settings row the arrows reached; after a click on one it only closes, so it never
  // turns a just-enabled Fast off.
  // The last level picked this opening, on any model: the next model clicked carries it.
  const [chosenLevel, setChosenLevel] = useState<string>();
  const [tuneKeys, setTuneKeys] = useState(false);
  const [profileOpen, setProfileOpen] = useState(false);
  const profileButton = useRef<HTMLButtonElement | null>(null);
  // The running model's level or Fast shows at once, until the session reports its own.
  const [held, setHeld] = useState<{ key: string; effort?: string; fast?: boolean }>();
  // A pick of another model (with level, Fast or provider) lands at once; its check shows until the
  // session reports the model (the Fast switch keeps the menu open on it).
  type Pending = { model: QuickModel; viaSearch: boolean };
  const [pending, setPendingState] = useState<Pending>();
  const pendingRef = useRef<Pending | undefined>(undefined);
  const setPending = (next: Pending | undefined) => {
    pendingRef.current = next;
    setPendingState(next);
  };
  // The row and query a level or Fast was picked by hand under: that pick, not the query's level or Fast, shows.
  const [handPicked, setHandPicked] = useState<{ query: string; key: string; level?: true; fast?: true }>();
  // A shown, unpicked model whose Fast was switched off here lands without Fast, and a click on the
  // switch lands nothing (#48444: one click changed the model and left Fast on).
  const [fastOffFor, setFastOffFor] = useState<string>();
  const [seen, setSeen] = useState({ effort: effort?.current, fast: fast?.checked });
  if (seen.effort !== effort?.current || seen.fast !== fast?.checked) {
    setSeen({ effort: effort?.current, fast: fast?.checked });
    setHeld(undefined);
  }
  const field = useRef<HTMLInputElement | null>(null);
  // The field takes the keyboard on mount, not a frame later, so a menu reopened at once (⌘⌃M right
  // after a pick) has its first key. Stable, so a re-render never takes the keyboard back from another
  // chip's just-opened menu.
  const fieldRef = useCallback((node: HTMLInputElement | null) => {
    field.current = node;
    if (node && !node.ownerDocument.activeElement?.closest(".acpmux-cols")) node.focus({ preventScroll: true });
  }, []);
  // A reopen while the closed popup is still mounted (its fade) keeps the same field, so the ref above
  // never reruns: take the keyboard as the menu opens.
  useLayoutEffect(() => {
    const node = field.current;
    const active = node?.ownerDocument.activeElement;
    if (open && node && !active?.closest(".acpmux-cols")) node.focus({ preventScroll: true });
  }, [open]);
  const updateAction = useRef<HTMLButtonElement | null>(null);
  // The menu never shrinks while open, so the edge away from the chip stays put. The floor is the largest
  // size since opening; the observer goes with the frame, which unmounts on close.
  const sizeHold = useRef<ResizeObserver | null>(null);
  const popupRef = useRef<HTMLElement | null>(null);
  const [popupNode, setPopupNode] = useState<HTMLElement | null>(null);
  // Column fades follow scroll, size (menu grows, window shrinks) and rows (tab or search). Observers go
  // with the body on close.
  const fadeWatch = useRef<(() => void) | null>(null);
  const bodyRef = useCallback((body: HTMLDivElement | null) => {
    fadeWatch.current?.();
    fadeWatch.current = null;
    if (!body || typeof ResizeObserver === "undefined" || typeof MutationObserver === "undefined") return;
    const lists = [...body.querySelectorAll<HTMLElement>(".acpmux-cols-list, .acpmux-cols-tune-scroll")];
    const all = () => lists.forEach(markFades);
    const sized = new ResizeObserver(all);
    const rows = new MutationObserver(all);
    for (const list of lists) {
      sized.observe(list);
      rows.observe(list, { childList: true });
    }
    all();
    fadeWatch.current = () => {
      sized.disconnect();
      rows.disconnect();
    };
  }, []);
  const frameRef = useCallback((frame: HTMLDivElement | null) => {
    sizeHold.current?.disconnect();
    sizeHold.current = null;
    const popup = frame?.parentElement;
    popupRef.current = popup ?? null;
    // The portal mounts after the open render's effects: measure and size it now.
    setPopupNode(popup ?? null);
    if (!frame || !popup || typeof ResizeObserver === "undefined") return;
    // Width is set elsewhere (longest name of every tab, or the person's own, modelMenuWidth.ts); only
    // height is held here.
    let height = 0;
    const observer = new ResizeObserver(() => {
      // A person's height (heightOf) or a drag in progress sets it: nothing to hold.
      if (frame.style.height) return;
      const box = frame.getBoundingClientRect();
      if (box.height > height) {
        height = box.height;
        // Never past the frame's own cap: min-height beats max-height.
        frame.style.minHeight = `min(${height}px, var(--acpmux-cols-max-height), var(--available-height, var(--acpmux-cols-max-height)))`;
      }
    });
    observer.observe(frame);
    sizeHold.current = observer;
  }, []);
  const modelsList = useRef<HTMLDivElement | null>(null);
  // A search removes rows, which would jump to their new slots in one frame. A row moving at most two
  // rows keeps its old place for the landing frame and glides on one clock (CSS keyframe, see
  // quickModelColumns.css). A farther row would fly across the list under non-gliding headings and leave
  // frames with no rows (Lucas 2026-11-25: "make the searching less snappy"), so after a keystroke it
  // fades in at its new slot, like a row the search just found. A tab is another list: rows are there at
  // once. A keystroke that only removes rows glides the rest up; one that adds fades them in. Nothing else glides.
  const flipSlots = useRef<Map<string, number>>(new Map());
  const flipQuery = useRef(query);
  useLayoutEffect(() => {
    const list = modelsList.current;
    if (!list) {
      flipSlots.current = new Map();
      flipQuery.current = query;
      return;
    }
    // Another tab is another list: a model it shares (a starred one under its harness) is there at once,
    // never gliding from its slot in the old list; only a keystroke glides (below).
    const typed = flipQuery.current !== query;
    flipQuery.current = query;
    // Each keystroke shows its matches from the top, the first heading too (ModelRowWindow scrolls there).
    // Only the drawn rows glide or fade in: a keystroke that moves hundreds of rows animates a view's worth.
    const top = list.getBoundingClientRect().top - list.scrollTop;
    const slots = new Map<string, number>();
    const reduced = typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;
    const rows = [...list.querySelectorAll<HTMLElement>("[data-flip]")];
    // Read every row's slot first, then write: one layout, not one per row.
    const places = rows.map((row) => {
      const box = row.getBoundingClientRect();
      return { slot: box.top - top, height: box.height };
    });
    const moved: [HTMLElement, number][] = [];
    const entering: HTMLElement[] = [];
    const before = flipSlots.current;
    // A row drawn past the view's edges (ModelRowWindow's overscan) is not one the keystroke brought in.
    const shownTop = list.scrollTop;
    const offView = (slot: number, height: number) =>
      list.clientHeight > 0 && (slot + height <= shownTop || slot >= shownTop + list.clientHeight);
    rows.forEach((row, at) => {
      const key = row.dataset.flip ?? "";
      const { slot, height } = places[at]!;
      slots.set(key, slot);
      // Only a keystroke glides rows: a pick or late data never moves a row in an open list (the list
      // holds its order, pickerHeldOrder.ts), and a glide there drew two rows in one slot.
      if (reduced || !typed || before.size === 0) return;
      const was = before.get(key);
      if (was === undefined && offView(slot, height)) return;
      const dy = was === undefined ? Number.POSITIVE_INFINITY : was - slot;
      if (Math.abs(dy) < 0.5) return;
      if (Math.abs(dy) <= height * 2) moved.push([row, dy]);
      else if (typed) entering.push(row);
    });
    // A row fading in where another glides out draws one over the other (a just-found heading over the
    // first model), so when a keystroke brings rows in, the others take their slots at once.
    if (entering.length > 0) moved.length = 0;
    for (const [row, dy] of moved) {
      row.style.setProperty("--flip-dy", `${dy}px`);
      row.removeAttribute("data-flipping");
    }
    for (const row of entering) row.removeAttribute("data-entering");
    if (moved.length > 0 || entering.length > 0) void list.offsetWidth;
    for (const [row] of moved) {
      row.setAttribute("data-flipping", "");
      row.addEventListener("animationend", () => row.removeAttribute("data-flipping"), { once: true });
    }
    for (const row of entering) {
      row.setAttribute("data-entering", "");
      row.addEventListener("animationend", () => row.removeAttribute("data-entering"), { once: true });
    }
    flipSlots.current = slots;
  });
  // A commit of the models window alone (a scroll, rows measured) draws or moves rows: the next keystroke
  // glides them from where they draw now, read as the glide above reads them.
  const recordFlipSlots = useCallback((list: HTMLElement) => {
    const top = list.getBoundingClientRect().top - list.scrollTop;
    const slots = new Map<string, number>();
    for (const row of list.querySelectorAll<HTMLElement>("[data-flip]"))
      slots.set(row.dataset.flip ?? "", row.getBoundingClientRect().top - top);
    flipSlots.current = slots;
  }, []);
  // The list as state too: the popup draws it after `open` turns true, so an effect keyed on `open` ran
  // before it existed and never watched its width (the star sat on the check in a narrowed menu, Lucas
  // 2026-11-11).
  const [modelsListElement, setModelsListElement] = useState<HTMLDivElement | null>(null);
  const holdModelsList = useCallback((element: HTMLDivElement | null) => {
    modelsList.current = element;
    setModelsListElement(element);
  }, []);
  const railList = useRef<HTMLDivElement | null>(null);
  // Menu width: the person's own (edge drag), else the longest model name of every tab, so it never
  // changes between tabs; a narrower menu wraps a longer name.
  const ownWidth = useModelMenuWidth();
  const [natural, setNatural] = useState<{ key: string; width: number; effort?: number; height?: number }>();
  // A drag in progress owns the width: a render meanwhile (a streaming reply) never resets it.
  const dragging = useRef(false);
  const widthOf = useCallback(
    (popup: HTMLElement | null | undefined) => {
      if (!popup || dragging.current) return;
      const available = "var(--available-width, calc(100vw - 24px))";
      const column = popup.ownerDocument.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
      const room = column ? `min(${Math.max(0, column.width - 10)}px, ${available})` : available;
      popup.style.minWidth = `min(${ownWidth ? `${MODEL_MENU_MIN_WIDTH}px` : "var(--acpmux-cols-min-width)"}, ${room})`;
      if (ownWidth) {
        // A dragged width is the person's, from the drag's floor up to the window.
        popup.style.width = `min(${ownWidth}px, ${room})`;
        popup.style.maxWidth = room;
        return;
      }
      // Default: the longest name's width in em of the menu's type, so it scales with interface scale and
      // chrome text size. The stylesheet's floor (28.5em) and cap (40em) hold; a longer name wraps.
      popup.style.width = natural ? `min(${natural.width}em, ${room})` : "";
      popup.style.maxWidth = `min(40em, ${room})`;
=======
  const setButtonNode = useCallback(
    (node: HTMLButtonElement | HTMLAnchorElement | null) => {
      const el = node && node.tagName === "BUTTON" ? (node as HTMLButtonElement) : null;
      buttonRef.current = el;
      setChipElement(el);
      setRefCurrent(trigger, el);
>>>>>>> theirs
    },
    [trigger],
  );

  return (
    <>
      <Button
        bare
        ref={setButtonNode}
        type="button"
        className="ui-button acpmux-picker-button"
        data-menu={chip["data-menu"]}
        data-popup-open={open ? "" : undefined}
        aria-label={chip.label}
        title={chip.title}
        data-tooltip-shortcut={chip["data-tooltip-shortcut"]}
        {...press}
        onPointerDown={(event) => {
          press.onPointerDown(event);
          if (isMousePress(event)) event.preventDefault();
        }}
        onKeyDown={(event) => {
          if (event.key !== "ArrowDown" || open) return;
          event.preventDefault();
          onOpenChange(true);
        }}
      >
        {children}
      </Button>

      {open && (
        <ColumnsPopoverSession
          id={press["aria-controls"]}
          side={side}
          chipElement={chipElement}
          menu={menu}
          accounts={accounts}
          onPendingChange={(hasPending) => {
            hasPendingPickRef.current = hasPending;
          }}
          onFinish={finish}
          onForceClose={() => onOpenChange(false)}
          onOpenAdd={() => {
            finish(false, true);
            openModelSettings();
          }}
        />
      )}
    </>
  );
}

/// Mounted ONLY while the popover is open: owns the session reducer, layout measurement, and 3 columns.
function ColumnsPopoverSession({
  id,
  side,
  chipElement,
  menu,
  accounts,
  onPendingChange,
  onFinish,
  onForceClose,
  onOpenAdd,
}: {
  id: string | undefined;
  side: "top" | "bottom";
  chipElement: HTMLButtonElement | null;
  menu: ColumnsMenu;
  accounts: AccountListHandle;
  onPendingChange(hasPending: boolean): void;
  onFinish(next: boolean, back?: boolean): void;
  onForceClose(): void;
  onOpenAdd(): void;
}) {
  const t = useT();
  const { families, effort, fast, auth, search, setup } = menu;
  const current = readCurrent(menu);
  const currentFamily = readCurrent(families);
  const currentEffort = readCurrent(effort);
  const account = menu.ownModel ? undefined : menu.account;

  const starredText = t("picker.starred");
  const list = useMemo<QuickFamily[]>(
    () =>
      families.list.some((family) => family.starred)
        ? families.list
        : [{ id: STARRED_TAB, name: starredText, starred: true, models: [], more: [] }, ...families.list],
    [families.list, starredText],
  );

  const [state, dispatch] = useReducer(pickerSessionReducer, undefined, () =>
    createInitialSessionState(list, families),
  );

  // Clear optimistic session edit once the session reports its updated effort/fast.
  const [seenSession, setSeenSession] = useState({ effort: currentEffort, fast: fast?.checked });
  if (seenSession.effort !== currentEffort || seenSession.fast !== fast?.checked) {
    setSeenSession({ effort: currentEffort, fast: fast?.checked });
    dispatch({ type: "setSessionEdit", edit: undefined });
  }

  const shown =
    list.find((family) => family.id === state.tab) ??
    list.find((family) => family.id === currentFamily) ??
    list.find((family) => !family.starred);

  // An external harness switch while open moves the menu to that harness's tab (cmux#55750),
  // unless a pick made on Starred just landed (keep Starred).
  const [seenCurrent, setSeenCurrent] = useState(currentFamily);
  if (currentFamily !== seenCurrent) {
    setSeenCurrent(currentFamily);
    const pickedOnStarred =
      !!state.pendingPick && state.pendingPick.model.family === currentFamily && !!shown?.starred && !state.query;
    if (currentFamily) {
      dispatch({
        type: "harnessChanged",
        nextTab: heldTab(families) ?? currentFamily,
        keepCurrentTab: pickedOnStarred,
      });
    }
  }

  // Keep the outer shell's focus-return check in sync with whether a pick is currently pending.
  useLayoutEffect(() => {
    onPendingChange(state.pendingPick !== undefined);
  }, [state.pendingPick, onPendingChange]);

  const field = useRef<HTMLInputElement | null>(null);
  const [fieldElement, setFieldElement] = useState<HTMLInputElement | null>(null);
  const fieldRef = useCallback((node: HTMLInputElement | null) => {
    field.current = node;
    setFieldElement(node);
    if (node && !node.ownerDocument.activeElement?.closest(".acpmux-cols")) {
      focusRoute(node, "person", "model menu opened: focus search field", { preventScroll: true });
    }
  }, []);
  const [modelsListElement, setModelsListElement] = useState<HTMLDivElement | null>(null);
  const [updateActionElement, setUpdateActionElement] = useState<HTMLButtonElement | null>(null);
  const setUpdateActionNode = useCallback((node: HTMLButtonElement | HTMLAnchorElement | null) => {
    setUpdateActionElement(node && node.tagName === "BUTTON" ? (node as HTMLButtonElement) : null);
  }, []);

  // Rail tabs in the user's persisted drag order (Starred always first).
  const order = useModelPickerOrder();
  const tabs = useMemo(
    () =>
      orderTabs(
        familyTabs(list).map((entry) => ({ ...entry, starred: entry.routes.some((route) => route.starred) })),
        order,
      ),
    [list, order],
  );
  const dropTab = (key: string, to: number) =>
    setModelPickerOrder(
      droppedOrder(
        order,
        tabs.filter((entry) => !entry.starred).map((entry) => entry.key),
        key,
        to,
      ),
    );
  const shownTab = tabs.find((entry) => entry.routes.some((route) => route.id === shown?.id));

  // Search matches (at most one search call per unique query text).
  const found = useMemo(() => (state.query && search ? search.find(state.query) : undefined), [state.query, search]);
  const groups = useMemo(
    () => (found ? searchGroups(found, list, currentFamily) : undefined),
    [found, list, currentFamily],
  );
<<<<<<< ours
  // The list: a search's matches under their family's name, else the tab's models, then Legacy ones.
  const fresh: QuickModel[] = groups
=======

  // Flat model list for the active tab (order is invariant to selection).
  const rows: QuickModel[] = groups
>>>>>>> theirs
    ? groups.flatMap((group) => group.rows)
    : shown
      ? [...shown.models, ...shown.more]
      : [];
<<<<<<< ours
  const isRunning = (model: QuickModel) =>
    model.family === families.current && (model.id === current || runsOffers(model, current));
  // Only beside other rows: a tab listing none (a harness that picks its own model) keeps its note.
  if (!query && current && shown?.id && shown.id === families.current && fresh.length > 0 && !fresh.some(isRunning)) {
    // Named as the chip names it ("Fable 5.2 · 1M context"), not by its id ("claude-fable-5-2[1m]").
    fresh.unshift({ id: current, name: modelIdName(current, t), family: shown.id });
  }
  // A tab keeps the order it first drew in this opening (pickerHeldOrder.ts): a pick, or data landing
  // late, re-sorts the tab's models (the running model leads its line), and the open list shuffled under
  // the pointer (Leo 2026-12-08: "weird shuffle aniation behaviour"). The next opening sorts afresh.
  const heldOrders = useRef(new Map<string, Map<string, number>>());
  if (!open && heldOrders.current.size > 0) heldOrders.current = new Map();
  const heldTabId = !groups && open && shown ? shown.id : undefined;
  let heldOrder = heldTabId !== undefined ? heldOrders.current.get(heldTabId) : undefined;
  if (heldTabId !== undefined && !heldOrder && fresh.length > 0) {
    heldOrder = heldRanks(fresh, rowKey);
    heldOrders.current.set(heldTabId, heldOrder);
=======
  const isRunning = (model: QuickModel) => isModelRunning(model, currentFamily, current);
  if (!state.query && current && shown?.id && shown.id === currentFamily && rows.length > 0 && !rows.some(isRunning)) {
    rows.unshift({ id: current, name: modelIdName(current, t), family: shown.id });
>>>>>>> theirs
  }
<<<<<<< ours
  const rows: QuickModel[] = heldOrder ? inHeldOrder(fresh, heldOrder, rowKey) : fresh;
  // Rows listed twice under one name (two routes of one model) show their model id under the name, so
  // variants read apart (Lawrence 2026-11-05). One pass; `rows` is rebuilt each render.
=======

>>>>>>> theirs
  const twins = twinRows(groups ?? [{ id: "", name: "", rows }]);
  const runningIndex = rows.findIndex(isRunning);
  const heldFor = families.held;
  const heldIndex = heldFor ? rows.findIndex((model) => isModelHeld(model, heldFor)) : -1;
  const used = families.used;

  const locked = !state.query && !!shown?.locked;
  const firstIndex = locked && rows.length > 0 ? 0 : rows.findIndex((model) => !model.disabled);
  const sessionRow: QuickModel | undefined =
    runningIndex < 0 && currentFamily && (current || effort || fast) && (!shown || shown.id === currentFamily)
      ? { id: current ?? "", name: current ? modelIdName(current, t) : "", family: currentFamily }
      : undefined;

  // Highlighted row resolved by stable ModelKey — never drifts when rows change.
  const hl = resolveHighlightIndex({
    rows,
    activeModelKey: state.activeModelKey,
    query: state.query,
    heldIndex,
    runningIndex,
    hasSessionRow: sessionRow !== undefined,
    firstIndex,
  });
  const focus = hl >= 0 ? rows[hl] : sessionRow;
  const runs = (model: QuickModel) => (sessionRow !== undefined && model === sessionRow) || isRunning(model);
  const focusRuns = !!focus && runs(focus);

  const sessionLevels = sessionLevelsOf(effort);
  const ultracodeFamilies = useMemo(
    () => new Set(families.list.filter((family) => family.ultracode).map((family) => family.id)),
    [families.list],
  );
  const levelsOf = (model: QuickModel) =>
    resolveLevelsForModel({
      model,
      runsModel: runs(model),
      sessionLevels,
      ultracodeFamilies,
      t,
<<<<<<< ours
    );
    return ultracodeFamilies.has(model.family) && levels.some((choice) => choice.id === "xhigh")
      ? [...levels, { id: "ultracode", name: t("effort.level.ultracode") }]
      : levels;
  };
  /// The level another model carries: the chat's if that model has it, else the nearest (#48444: Medium onto a Low/High model keeps a neighbor, not its far default), else the recommended one. Ultracode carries as Extra High. None when the model has no levels.
  const carriedLevel = (model: QuickModel) => {
    const choices = levelsOf(model);
    if (!choices.length) return undefined;
    // Another harness's model comes back on that harness's own last level (cmux#74125: Antigravity's
    // Extra High never carries onto Claude Code), unless a level was picked in this opening.
    const own =
      model.family !== families.current && heldFor?.family !== model.family
        ? families.list.find((family) => family.id === model.family)?.startEffort
        : undefined;
    const now = chosenLevel ?? own ?? held?.effort ?? effort?.current;
    if (now === "ultracode" && choices.some((choice) => choice.id === "xhigh")) return "xhigh";
    return nearestLevel(now, choices) ?? model.defaultEffort ?? choices.find((choice) => choice.recommended)?.id;
  };
  /// Fast as another model lands it: its own (a search's "fast"), else the chat's where that model runs Fast (#48444).
  const carriedFast = (model: QuickModel) =>
    fastOffFor !== `${model.family}\u0000${model.id}` &&
    (!!model.fast || (!!(held?.fast ?? fast?.checked) && !!model.canFast));
  // Lowest first: Low up to Max, then Ultracode (Lucas 2026-11-12).
  const ownLadder = focus ? levelsOf(focus) : [];
  // Every level of the tab's rows, the shown model's own enabled and the rest disabled, so the column
  // keeps its rows as the highlight or a pick moves between models (Max and Ultra came and went). A
  // search mixes harnesses' ladders and keeps the shown model's own.
  const ownLevelIds = new Set(ownLadder.map((choice) => choice.id));
  const ladder =
    ownLadder.length > 0 && !groups
      ? mergedLadder([ownLadder, ...rows.map(levelsOf)]).map(
          (choice) => ownLadder.find((own) => own.id === choice.id) ?? choice,
        )
      : ownLadder;
  const levelOff = (id: string) => !ownLevelIds.has(id);
  // The key includes the names' font, so density, Text Size or font changes re-measure on next open; a loading web font re-measures once loaded.
  // The effort column is measured from a level row: with none shown, the width is kept and re-measured when one draws.
  const tuneHasLevels = ladder.length > 0;
  // One fixed default height in every chat (Lucas 2026-11-12: "we should have a default fixed height"): search row, six levels (Low to Ultracode) and Fast, measured from drawn rows so it follows density and text size. More levels scroll between heading and Fast; providers scroll under the levels. An edge drag sets the person's own height.
  useLayoutEffect(() => {
    if (!open) return;
    const key = `${namesKey}\u0001${effortKey}\u0001${menuNameFont(modelsList.current)}`;
    if (natural?.key === key) return;
    const tune = modelsList.current
      ?.closest(".acpmux-cols-body")
      ?.querySelector<HTMLElement>(":scope > .acpmux-cols-tune");
    const effortWidth = effortColumnWidth(effortLabels, tune);
    const width = naturalMenuWidth(names, modelsList.current, effortWidth);
    const metrics = tuneMetrics(tune);
    const height = metrics ? fitMenuHeight(DEFAULT_TUNE_SHAPE, metrics) : undefined;
    const settled = (effortWidth !== undefined && height !== undefined) || effortLabels.length === 0;
    const menu = modelsList.current?.closest<HTMLElement>(".acpmux-cols");
    const em = menu ? Number.parseFloat(getComputedStyle(menu).fontSize) : NaN;
    // Kept in em of the menu's type (widthOf), not px; the effort column's fit stays in px.
    if (width && em > 0)
      setNatural({
        key: settled ? key : `${key}\u0002`,
        width: width / em,
        ...(effortWidth ? { effort: effortWidth } : {}),
        ...(height ? { height } : {}),
      });
  }, [open, names, namesKey, effortLabels, effortKey, natural?.key, popupNode, tuneHasLevels]);
  const keyOf = (model: QuickModel) => `${model.family}\u0000${model.id}`;
  const focusKey = focus ? keyOf(focus) : "";
  type Shown = {
    model: QuickModel;
    effort?: string;
    fast: boolean;
    chosen: boolean;
    picked?: QuickModel;
    named?: QuickModel;
  };
  /// What the settings column shows for `row` and a pick of it lands (model or provider, level, Fast): one
  /// set by hand on this row under this query, else the search's ("neon xhigh" over Neon held at Medium, user
  /// report 2026-12-06), else a pick here or a held fork pick, else the session's, else the carried one.
  const shownFor = (row: QuickModel): Shown => {
    const key = keyOf(row);
    const runsRow = runs(row);
    const picked =
      pending && (keyOf(pending.model) === key || row.offers?.some((o) => keyOf(o) === keyOf(pending.model)))
        ? pending.model
        : !pending && heldFor && isHeld(row)
          ? {
              ...withoutChoice(row),
              ...(heldFor.effort ? { effort: heldFor.effort } : {}),
              ...(heldFor.fast ? { fast: true } : {}),
            }
          : undefined;
    const hand = handPicked?.key === key && handPicked.query === typedKey(query) ? handPicked : undefined;
    const typed = query ? { effort: hand?.level ? undefined : row.effort, fast: !hand?.fast && !!row.fast } : undefined;
    const named = typed && (typed.effort || typed.fast) ? { ...withoutChoice(row), ...typed } : undefined;
    const mine = runsRow && held?.key === key ? held : undefined;
    return {
      model: picked ?? row,
      effort:
        named?.effort ??
        picked?.effort ??
        mine?.effort ??
        (runsRow ? effort?.current : (row.effort ?? carriedLevel(row))),
      fast: named?.fast
        ? true
        : picked
          ? !!picked.fast
          : (mine?.fast ?? (runsRow ? !!fast?.checked : carriedFast(row))),
      // A level shows a check when really chosen: the session's, or picked here, or named.
      chosen: runsRow || !!picked?.effort || !!named?.effort,
      ...(picked ? { picked } : {}),
      ...(named ? { named } : {}),
    };
  };
=======
    });

  const ladder = focus ? levelsOf(focus) : [];
  const { align, anchor, setBodyNode, setFrameNode, natural, startResize, resetWidth, resetHeight } = usePickerLayout({
    chipElement,
    modelsListElement,
    side,
    list,
    effort,
    fast,
    tuneHasLevels: ladder.length > 0,
    t,
  });

  const shownFor = (row: QuickModel): ShownSettings =>
    resolveShownSettings({
      row,
      runsRow: runs(row),
      state,
      families,
      effort,
      fast,
      levelsOf,
    });

  const focusKey = focus ? modelKeyOf(focus) : "";
>>>>>>> theirs
  const setting = focus ? shownFor(focus) : undefined;
  const picked = setting?.picked;
  const canLandEffort = focusRuns ? !!effort : menu.inlineEffort === true;
  const offers = focus?.offers && focus.offers.length > 1 ? focus.offers : [];
  const runningOffer = picked
    ? focus?.offers?.find((offer) => modelKeyOf(offer) === modelKeyOf(picked))
    : focus?.offers?.find((offer) => offer.id === current && focus.family === currentFamily);
  const fastShown = focus ? (focusRuns ? !!fast : !!focus.canFast) : false;
  const focusOff = !!focus?.disabled;
  const isChosen = (model: QuickModel) => isModelChosen(model, state.pendingPick, heldFor, currentFamily, current);

  const tuneRows: TuneRow[] = [
    ...ladder.map((choice) => ({ kind: "level" as const, choice })),
    ...offers.map((offer) => ({ kind: "offer" as const, offer })),
    ...(fastShown ? [{ kind: "fast" as const }] : []),
  ];
  const activeTuneIndex = resolveTuneIndex(tuneRows, state.activeTuneKey);
  const resolvedTuneKey = tuneRows[activeTuneIndex] ? tuneKeyOf(tuneRows[activeTuneIndex]!) : null;

  const close = () => onFinish(false, true);

  const hold = (model: QuickModel, choice: { effort?: string; fast?: boolean }) => {
    if (model.disabled) return;
    const base = withoutChoice(model);
    const nextModel: QuickModel = {
      ...base,
      ...(choice.effort ? { effort: choice.effort } : {}),
      ...(choice.fast !== undefined ? { fast: choice.fast } : {}),
    };
    const viaSearch = !!state.query;
    onPendingChange(true);
    dispatch({ type: "setPendingPick", pick: { model: nextModel, viaSearch } });
    if (viaSearch && menu.search) menu.search.pick(nextModel);
    else menu.families.onPick(nextModel);
  };

  const fastNamed = (row: QuickModel, on: boolean) =>
    on ? true : (runs(row) ? !!fast : !!row.canFast) ? false : undefined;

  const land = (row: QuickModel, next: ShownSettings, byHand = false) => {
    if (row.disabled) return;
    const target = next.model;
    const targetKey = modelKeyOf(target);
    const rowKey = modelKeyOf(row);
    const canLand = runs(row) && byHand ? !!effort : menu.inlineEffort === true || (runs(row) && !!effort);
    const lands = canLand && (next.chosen || !next.picked) ? next.effort : undefined;
    const pendingModel = state.pendingPick?.model;
    const pendingHere = !!pendingModel && targetKey === modelKeyOf(pendingModel);
    const rowHeld = state.sessionEdit?.key === rowKey ? state.sessionEdit : undefined;
    const now = runs(target)
      ? {
          effort: rowHeld?.effort ?? (pendingHere ? pendingModel?.effort : undefined) ?? currentEffort,
          fast: rowHeld?.fast ?? ((pendingHere && !!pendingModel?.fast) || !!fast?.checked),
        }
      : { effort: next.picked?.effort, fast: !!next.picked?.fast };
    const same = (lands === undefined || lands === now.effort) && next.fast === now.fast;
    if (runs(target) && byHand) {
      if (same) return;
      if (pendingHere) onPendingChange(false);
      dispatch({
        type: "setSessionEdit",
        edit: {
          ...rowHeld,
          key: rowKey,
          ...(lands ? { effort: lands } : {}),
          fast: next.fast,
        },
        clearPending: pendingHere,
      });
      if (lands && lands !== now.effort) effort?.onPick(lands);
      if (fast && next.fast !== now.fast) fast.onChange(next.fast);
      return;
    }
    if (runs(target) && (heldFor || (pendingModel && !pendingHere))) {
      if ((lands === undefined || lands === currentEffort) && next.fast === !!fast?.checked) {
        onPendingChange(false);
        dispatch({ type: "setPendingPick", pick: undefined });
        menu.families.onPick(withoutChoice(target));
      } else hold(target, { ...(lands ? { effort: lands } : {}), fast: fastNamed(row, next.fast) });
      return;
    }
    if (same && (runs(target) || (next.picked && modelKeyOf(next.picked) === targetKey))) return;
    if (next.fast && state.fastOffFor === rowKey) dispatch({ type: "setFastOffFor", key: undefined });
    hold(target, { ...(lands ? { effort: lands } : {}), fast: fastNamed(row, next.fast) });
    if (state.fastOffFor === rowKey && !next.fast && target.family === currentFamily && fast?.checked) {
      fast.onChange(false);
    }
  };

  const pickModel = (model: QuickModel) => {
    if (model.disabled) return;
    dispatch({ type: "highlightModel", key: modelKeyOf(model), col: 1 });
    land(model, shownFor(model));
  };

  const handHere = () => {
    const at = { query: typedKey(state.query), key: focusKey };
    return state.handPicked?.key === at.key && state.handPicked.query === at.query ? state.handPicked : at;
  };
  const noCarried = (shownSetting: ShownSettings): ShownSettings =>
    shownSetting.chosen ? shownSetting : { ...shownSetting, effort: undefined };

  const pickLevel = (value: string, tuneKey?: string) => {
    if (!focus || !setting || focusOff || !canLandEffort) return;
    if (tuneKey) dispatch({ type: "highlightTune", key: tuneKey, col: 2, tuneKeys: false });
    dispatch({ type: "setChosenLevel", level: value });
    dispatch({ type: "setHandPicked", handPicked: { ...handHere(), level: true } });
    land(focus, { ...setting, effort: value, chosen: true }, true);
  };

  const toggleFast = (tuneKey?: string) => {
    if (!focus || !setting || focusOff) return;
    if (tuneKey) dispatch({ type: "highlightTune", key: tuneKey, col: 2, tuneKeys: false });
    dispatch({ type: "setHandPicked", handPicked: { ...handHere(), fast: true } });
    if (setting.fast && !picked && !focusRuns) {
      dispatch({ type: "setFastOffFor", key: focusKey });
      return;
    }
    land(focus, { ...noCarried(setting), fast: !setting.fast }, true);
  };

  const pickOffer = (offer: QuickModel & { provider: string }, tuneKey?: string) => {
    if (!focus || !setting || focusOff) return;
    if (tuneKey) dispatch({ type: "highlightTune", key: tuneKey, col: 2, tuneKeys: false });
    land(focus, { ...noCarried(setting), model: offer });
  };

  const runTune = (index: number) => {
    const row = tuneRows[index];
    if (!row) return;
    if (row.kind === "level") return levelOff(row.choice.id) ? undefined : pickLevel(row.choice.id);
    if (row.kind === "offer") return pickOffer(row.offer);
    return toggleFast();
  };

  const showTab = (index: number) => {
    const entry = tabs[index];
    if (!entry) return;
    const family = leadRoute(entry, currentFamily);
    if (entry.routes.length === 1 && family.launch && !family.note) {
      close();
      families.onLaunch?.(family.id);
      return;
    }
    dispatch({ type: "selectTab", tab: family.id, col: 1, railKeys: false });
  };

  const moveTab = (index: number) => {
    const entry = tabs[index];
    if (!entry) return;
    dispatch({ type: "selectTab", tab: leadRoute(entry, currentFamily).id, col: 0, railKeys: true });
  };

  const showRoute = (route: QuickFamily) => {
    if (route.launch && !route.note) {
      close();
      families.onLaunch?.(route.id);
      return;
    }
    dispatch({ type: "selectTab", tab: route.id, keepProfile: true });
  };

  const columnKeys = (event: React.KeyboardEvent<HTMLDivElement>) => {
    const commandDigit = event.metaKey && !event.ctrlKey && !event.altKey && /^[1-9]$/.test(event.key);
    if ((event.metaKey && !commandDigit) || event.ctrlKey || event.altKey || event.nativeEvent.isComposing) return;
    if (event.target !== fieldElement && event.target !== event.currentTarget && event.target !== modelsListElement)
      return;
    const step = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
    const clamp = (n: number, length: number) => Math.max(0, Math.min(length - 1, n));
    if (step) {
      event.preventDefault();
      if (state.col === 0) {
        const at = tabs.findIndex((entry) => entry === shownTab);
        moveTab(clamp(at + step, tabs.length));
      } else if (state.col === 1) {
        if (step > 0 && updateActionElement && (rows.length === 0 || hl === rows.length - 1)) {
          focusRoute(updateActionElement, "person", "arrow down past models: focus update footer");
          updateActionElement.scrollIntoView?.({ block: "nearest" });
          return;
        }
        const nextKey = stepModelKey(rows, hl, step);
        if (nextKey !== null) dispatch({ type: "highlightModel", key: nextKey });
      } else {
        const nextTune = stepTuneKey(tuneRows, activeTuneIndex, step);
        dispatch({ type: "highlightTune", key: nextTune, col: 2, tuneKeys: true });
      }
      return;
    }
    if ((event.key === "ArrowLeft" || event.key === "ArrowRight") && !state.query) {
      event.preventDefault();
      const next = (event.key === "ArrowLeft" ? Math.max(0, state.col - 1) : Math.min(2, state.col + 1)) as Column;
      dispatch({ type: "setCol", col: next, railKeys: next === 0, tuneKeys: next === 2 });
      return;
    }
    if (event.key === "Enter") {
      event.preventDefault();
      const launchOnly = shownTab?.routes.length === 1 && shown?.launch && !shown.note ? shown : undefined;
      if (launchOnly && (state.col === 0 || rows.length === 0)) {
        onForceClose();
        families.onLaunch?.(launchOnly.id);
        return;
      }
      if (state.col === 2 && state.tuneKeys) runTune(activeTuneIndex);
      else if (state.col === 1 && focus && setting && focus !== sessionRow) land(focus, setting);
      close();
      return;
    }
    if ((commandDigit || !state.query) && /^[1-9]$/.test(event.key)) {
      const target = rows[Number(event.key) - 1];
      if (!target) return;
      event.preventDefault();
      pickModel(target);
      close();
    }
  };

  const fieldKeys = useListKeys({
    onCommand: (command, _native, pressed) => {
      const event = pressed as React.KeyboardEvent<HTMLDivElement>;
      if (command === "list.next" || command === "list.previous")
        return columnKeys(asPlainKey(event, command === "list.next" ? "ArrowDown" : "ArrowUp"));
      if (command !== "list.leave" || !modelsListElement) return false;
      dispatch({ type: "setCol", col: 1 });
      focusRoute(modelsListElement, "person", "key style list key", { preventScroll: true });
    },
  });
  const keyDown = (event: React.KeyboardEvent<HTMLDivElement>) => {
    if (event.target === fieldElement) fieldKeys(event);
    if (!event.defaultPrevented) columnKeys(event);
  };
  const modelListCommand = (command: ListCommand, event: React.KeyboardEvent<HTMLDivElement>): boolean | void => {
    const map: Partial<Record<ListCommand, string>> = {
      "list.next": "ArrowDown",
      "list.previous": "ArrowUp",
      "list.open": "Enter",
      "list.back": "ArrowLeft",
    };
    if (command === "list.first" || command === "list.last") {
      const target = command === "list.first" ? rows[0] : rows.at(-1);
      if (target) dispatch({ type: "highlightModel", key: modelKeyOf(target) });
      return;
    }
    if (command === "list.search")
      return void focusRoute(fieldElement, "person", "key style list key", { preventScroll: true });
    const plain = map[command];
    if (!plain) return false;
    columnKeys(asPlainKey(event, plain));
  };

  // Account corner owner: highlighted model's family -> active tab -> chat's family.
  const byId = (familyId: string | undefined) =>
    familyId === undefined ? undefined : list.find((family) => family.id === familyId);
  const owner =
    (focus && byId(focus.family)) ??
    (shown && !shown.starred ? shown : undefined) ??
    (state.query ? byId(currentFamily) : undefined);
  const ownerTab = owner ? tabs.find((entry) => entry.routes.some((route) => route.id === owner.id)) : undefined;

  const pendingKey = state.pendingPick ? modelKeyOf(state.pendingPick.model) : "";
  const marksKey = `${rows.map(modelKeyOf).join("\u0001")}\u0002${pendingKey}\u0002${current ?? ""}`;

  return (
    <Popover
      id={id}
      open
      onOpenChange={(next, details) => {
        if (!next && details?.escape && (state.profileOpen || state.query)) {
          if (state.profileOpen) dispatch({ type: "setProfileOpen", open: false });
          else dispatch({ type: "clearQuery" });
          return;
        }
        onFinish(next, !!details?.escape);
      }}
      anchor={anchor}
      label={t("picker.model")}
      className="acpmux-cols"
      side={side}
      align={align}
      flip={false}
      popupSettle="own"
      initialFocus={field}
      finalFocus={false}
    >
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; the width also has its default */}
      <div
        className="acpmux-cols-resize"
        {...RESIZE_HANDLE_PROPS}
        data-edge={align === "end" ? "start" : "end"}
        aria-hidden="true"
        onPointerDown={(event) => startResize(event, "width")}
        onDoubleClick={resetWidth}
      />
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; the height also has its default */}
      <div
        className="acpmux-cols-resize-y"
        {...RESIZE_HANDLE_PROPS}
        data-edge={side === "top" ? "top" : "bottom"}
        aria-hidden="true"
        onPointerDown={(event) => startResize(event, "height")}
        onDoubleClick={resetHeight}
      />
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; both dimensions also have defaults */}
      <div
        className="acpmux-cols-resize-corner"
        {...RESIZE_HANDLE_PROPS}
        data-edge={align === "end" ? "start" : "end"}
        data-side={side === "top" ? "top" : "bottom"}
        aria-hidden="true"
        onPointerDown={(event) => startResize(event, "both")}
        onDoubleClick={() => {
          resetWidth();
          resetHeight();
        }}
      />
      {/* ui-allow: Up, Down, Left, Right and Return move through the columns, as in a column browser. */}
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- the field's keys bubble here: arrows move the columns */}
      <div
        ref={setFrameNode}
        className="acpmux-cols-frame"
        onKeyDown={keyDown}
        onPointerDown={(event) => {
          const target = event.target as Element;
          if (state.profileOpen && !target.closest?.(".acpmux-cols-corner, .acpmux-cols-card")) {
            dispatch({ type: "setProfileOpen", open: false });
          }
          if (
            target !== fieldElement &&
            !target.classList?.contains("acpmux-cols-list") &&
            !target.classList?.contains("acpmux-cols-tune-scroll")
          ) {
            event.preventDefault();
          }
        }}
      >
        <div
          ref={setBodyNode}
          className="acpmux-cols-body"
          style={
            natural?.effort ? ({ "--acpmux-cols-tune-fit": `${natural.effort}px` } as React.CSSProperties) : undefined
          }
          data-tune-fit={natural?.effort}
        >
<<<<<<< ours
          {/* The search row, its strips and the rail and models sit on the left; the effort column
              runs the whole height on the right, up to the search row (standup 2026-11-12, as T3 Code
              does it), so its Effort caption sits level with the search field. */}
          <div
            ref={bodyRef}
            className="acpmux-cols-body"
            style={
              natural?.effort ? ({ "--acpmux-cols-tune-fit": `${natural.effort}px` } as React.CSSProperties) : undefined
            }
            data-tune-fit={natural?.effort}
          >
            <div className="acpmux-cols-search">
              <span className="acpmux-cols-corner">
                {avatarShown && (
                  <button
                    ref={profileButton}
                    type="button"
                    className="acpmux-cols-profile"
                    aria-haspopup="dialog"
                    aria-expanded={profileOpen}
                    aria-label={`${ownerName} · ${t("picker.account")}: ${faceName}`}
                    title={`${ownerName} · ${faceName}`}
                    onPointerDown={(event) => event.preventDefault()}
                    onClick={() => setProfileOpen((was) => !was)}
                  >
                    <Avatar face={face} size={24} {...(badge ? { badge } : {})} />
                  </button>
                )}
                {/* No model on Starred (nothing starred, nothing picked): no account, so a plain person
                    ring, not a button (Lucas 2026-11-28: an empty corner read as missing). */}
                {!owner && (
                  <span className="acpmux-cols-profile" data-placeholder="">
                    <Avatar size={24} />
                  </span>
                )}
                {card}
              </span>
              <SearchIcon size={14} />
              <input
                ref={fieldRef}
                type="search"
                aria-label={t("picker.search")}
                placeholder={t("picker.search")}
                autoComplete="off"
                spellCheck={false}
                value={query}
                aria-activedescendant={col === 1 && hl >= 0 ? `acpmux-cols-model-${hl}` : undefined}
                onChange={(event) => {
                  setQuery(event.target.value);
                  setModelHl(event.target.value ? 0 : -1);
                  setCol(1);
                  setTuneHl(0);
                  setProfileOpen(false);
                }}
              />
            </div>
            <div className="acpmux-cols-strips">
              <hr className="acpmux-cols-sep" />
            </div>
            <div className="acpmux-cols-lists">
              <DrivenList
                ref={railList}
                kind="tablist"
                label={t("picker.harness")}
                className="acpmux-cols-list acpmux-cols-rail"
                onScroll={(event) => markFades(event.currentTarget)}
                data-col-focus={col === 0 && railKeys ? "" : undefined}
              >
                {tabs.map((entry, index) => {
                  const family = entry === shownTab && shown ? shown : leadRoute(entry, families.current);
                  const selected = !query && entry === shownTab;
                  // A started chat's own tab: the "used here" mark (UsedMark), drawn by the tab.
                  const ownTab = !!used && entry.routes.some((route) => route.id === families.current);
                  return (
                    <DrivenRow
                      key={entry.key}
                      kind="tab"
                      aria-selected={selected}
                      aria-label={entry.name}
                      // tooltip-allow: tab shows only the mark; title names the family and whether this chat ran it.
                      title={[entry.name, family.note, ownTab ? t("picker.usedHere") : undefined]
                        .filter(Boolean)
                        .join(" · ")}
                      data-used={ownTab ? used : undefined}
                      data-tooltip-side="left"
                      className="acpmux-cols-tab"
                      data-hl={selected ? "" : undefined}
                      data-off={
                        family.setUp || family.notInstalled || family.unavailable || (family.note && family.logInLabel)
                          ? ""
                          : undefined
                      }
                      // Starred stays first; other tabs move (railReorder.ts).
                      data-tab-key={entry.key}
                      data-movable={entry.starred ? undefined : ""}
                      onPointerDown={entry.starred ? undefined : (event) => startRailDrag(event, "y", dropTab)}
                      onPick={() => {
                        setCol(1);
                        showTab(index);
                      }}
                    >
                      {family.starred ? (
                        <StarIcon filled={selected} />
                      ) : symbolOf({ mark: entry.mark ?? family.mark }) ? (
                        <AgentMark agent={entry.mark ?? family.mark} size={16} />
                      ) : (
                        <span className="acpmux-cols-initial" aria-hidden="true">
                          {initialOf(entry.name)}
                        </span>
                      )}
                      {ownTab && used !== "glyph" && <UsedMark look={used} />}
                    </DrivenRow>
                  );
                })}
                {families.onAddHarness && (
                  <DrivenRow
                    tabbable
                    kind="button"
                    className="acpmux-cols-tab acpmux-cols-tab-add"
                    aria-label={t("modelPicker.addHarness")}
                    title={t("modelPicker.addHarness")}
                    data-tooltip-side="left"
                    onPick={() => {
                      close();
                      families.onAddHarness?.();
                    }}
                  >
                    <PlusIcon />
                  </DrivenRow>
                )}
              </DrivenList>

              {/* A picked model's harness being set up (harnessSetup.ts): aligned with the models
              column, never cutting across the left harness rail. */}
              {setup && (
                <div className="acpmux-cols-setup-wrap">
                  <output className="acpmux-cols-setup" data-busy={setup.busy ? "" : undefined}>
                    {setup.busy && <WaitSpinner size={12} className="acpmux-cols-setup-spinner" loading />}
                    <span className="acpmux-cols-setup-text">
                      <span>{setup.text}</span>
                      {setup.detail && (
                        // tooltip-allow: the installer's last line can run long; the strip shows one line
                        <span className="acpmux-cols-setup-detail" title={setup.detail}>
                          {setup.detail}
                        </span>
                      )}
                    </span>
                    {setup.actions.map((action) => (
                      <button
                        key={action.label}
                        type="button"
                        className="acpmux-cols-update-action"
                        onClick={action.run}
                      >
                        {action.label}
                      </button>
                    ))}
                  </output>
                  <hr className="acpmux-cols-sep" />
                </div>
              )}

              <DrivenList
                ref={holdModelsList}
                onListCommand={modelListCommand}
                kind="listbox"
                label={t("picker.model")}
                className="acpmux-cols-list"
                data-cmux-card-scroll=""
                data-cmux-scroll-only=""
                onScroll={(event) => markFades(event.currentTarget)}
                data-col-focus={col === 1 ? "" : undefined}
                data-locked={locked ? "" : undefined}
              >
                {/* A Cloud Connect row leads with the action and shows a reason when the picker has one. */}
                {!query && shown?.logIn && (locked || shown.cloudSoon || (shown.logInLabel && !shown.note)) && (
                  <DrivenRow
                    kind="button"
                    className="acpmux-cols-row acpmux-cols-unlock"
                    data-cloud-connect=""
                    onPick={() => {
                      close();
                      shown.logIn?.();
                    }}
                  >
                    <span className="acpmux-cols-name">{shown.logInLabel ?? t("harness.logIn")}</span>
                    {shown.cloudSoon ? (
                      <span className="acpmux-cols-detail" data-cloud-coming-soon="">
                        {t("picker.cloud.comingSoon")}
                      </span>
                    ) : (
                      (shown.cloudReason ?? shown.note) && (
                        <span className="acpmux-cols-detail">{shown.cloudReason ?? shown.note}</span>
                      )
                    )}
                  </DrivenRow>
                )}
                {/* The connection row for a Cloud start already waiting for setup. */}
                {!query && shown?.connect && (
                  <DrivenRow
                    kind="button"
                    className="acpmux-cols-row acpmux-cols-connect"
                    aria-disabled={shown.connect.connected || undefined}
                    onPick={() => {
                      if (shown.connect?.connected) return;
                      close();
                      shown.connect?.onConnect();
                    }}
                  >
                    <ClaudeConnectRow
                      name={shown.name}
                      {...(shown.mark ? { mark: shown.mark } : {})}
                      connected={shown.connect.connected}
                    />
                  </DrivenRow>
                )}
                {/* A harness this Mac lacks (or a signed-out one) leads its list with its note and its
                  Install or Log In row, above its catalog models, where the eye lands first. */}
                {tabEmpty && (
                  <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                    <span className="acpmux-cols-name">
                      {shown.setUp
                        ? t("harnesses.notInstalledNamed", { agent: shownTab?.name ?? shown.name })
                        : (shown.note ?? (shown.starred ? t("picker.starredNone") : t("picker.noModelsYet")))}
                    </span>
                  </div>
                )}
                {!query && shown?.note && rows.length > 0 && shown.setUp && (
                  <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                    <span className="acpmux-cols-name">
                      {t("harnesses.notInstalledNamed", { agent: shownTab?.name ?? shown.name })}
                    </span>
                  </div>
                )}
                {!query && !locked && !shown?.cloudSoon && shown?.note && shown.logIn && (
                  <DrivenRow
                    kind="button"
                    className="acpmux-cols-row"
                    onPick={() => {
                      close();
                      shown.logIn?.();
                    }}
                  >
                    <span className="acpmux-cols-name">{shown.logInLabel ?? t("harness.logIn")}</span>
                  </DrivenRow>
                )}
                {!query && shown?.cloudSoon && !shown.logIn && (
                  <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true" data-cloud-coming-soon="">
                    <span className="acpmux-cols-name">{t("picker.cloud.comingSoon")}</span>
                  </div>
                )}
                {!query && shown?.note && shown.setUp && (
                  <DrivenRow
                    kind="button"
                    className="acpmux-cols-row"
                    onPick={() => {
                      close();
                      shown.setUp?.();
                    }}
                  >
                    <span className="acpmux-cols-name">{t("harnesses.install")}</span>
                  </DrivenRow>
                )}
                <ModelRowWindow
                  list={modelsListElement}
                  items={items}
                  focus={focusItem}
                  followKey={`${tab}:${query}:${hl}`}
                  resetKey={query}
                  marksKey={marksKey}
                  renderItem={renderEntry}
                  onShown={markStarRooms}
                  onOwnCommit={recordFlipSlots}
                />
                {query && rows.length === 0 && (
                  <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                    <span className="acpmux-cols-name">{t("picker.noMatches")}</span>
                  </div>
                )}
              </DrivenList>
            </div>

            {/* The effort column always heads with Reasoning (Lucas 2026-11-12), in the search row: the line under that row
                runs on under it (Lucas 2026-11-12), and its text starts where the levels' does. The
                column's own label names it for assistive tech. */}
            <div className="acpmux-cols-caption acpmux-cols-tune-head" aria-hidden="true">
              {t("picker.reasoning")}
            </div>
            {/* The column's levels and providers scroll on their own, between the Reasoning heading and
                Fast, which stays fixed at the column's bottom (Lucas 2026-11-12). */}
            <div
              className="acpmux-cols-list acpmux-cols-tune"
              data-col-focus={col === 2 ? "" : undefined}
              data-locked={locked ? "" : undefined}
              aria-label={t("picker.reasoning")}
            >
              <div
                className="acpmux-cols-tune-scroll"
                data-cmux-card-scroll=""
                data-cmux-scroll-only=""
                onScroll={(event) => markFades(event.currentTarget)}
              >
                {/* A model with no levels says None, also one whose harness names its levels only once a
                  chat runs it (OpenCode, before a chat). */}
                {focus && (
                  <>
                    {ladder.length === 0 && (
                      <div className="acpmux-cols-row acpmux-cols-none" aria-disabled="true">
                        <span className="acpmux-cols-name">{t("picker.effortNone")}</span>
                      </div>
                    )}
                    {ladder.map((choice) =>
                      tuneRow(
                        choice.id,
                        levelChosen && choice.id === level,
                        focusOff || !canLandEffort || levelOff(choice.id),
                        () => pickLevel(choice.id),
                        <>
                          <span className="acpmux-cols-name">{choice.name}</span>
                          <span className="acpmux-cols-check">
                            {levelChosen && choice.id === level && <CheckIcon />}
                          </span>
                        </>,
                        "radio",
                        undefined,
                        !!named?.effort && choice.id === named.effort,
                      ),
                    )}
                    {offers.length > 0 && <div className="acpmux-cols-caption">{t("picker.provider")}</div>}
                    {offers.map((offer) =>
                      tuneRow(
                        offer.id,
                        offer === runningOffer,
                        focusOff || !!offer.disabled,
                        () => pickOffer(offer),
                        <>
                          <span className="acpmux-cols-name acpmux-cols-provider">{offer.provider}</span>
                          <span className="acpmux-cols-check">
                            {offer === runningOffer ? (
                              <CheckIcon />
                            ) : used && offer.id === current && focus.family === families.current ? (
                              <UsedMark look={used} />
                            ) : null}
                          </span>
                        </>,
                        "radio",
                        `${offer.provider} · ${offer.id}`,
                      ),
                    )}
                  </>
                )}
              </div>
              {focus && fastShown && (
                <div className="acpmux-cols-tune-foot">
                  {tuneRow(
                    "fast",
                    fastOn,
                    focusOff,
                    toggleFast,
                    <>
                      <span className="acpmux-cols-name">{t("picker.chipFast")}</span>
                      <span className="acpmux-cols-switch" data-on={fastOn ? "" : undefined} aria-hidden="true" />
                    </>,
                    "switch",
                    undefined,
                    !!named?.fast,
                  )}
                </div>
              )}
            </div>
          </div>
          {menu.updates ? (
            <HarnessUpdatesSection
              updates={menu.updates}
              onOwnUpdate={close}
              firstAction={updateAction}
              onFirstKeyDown={(event) => {
                if (event.key !== "ArrowUp") return;
                event.preventDefault();
                field.current?.focus();
=======
          <div className="acpmux-cols-search">
            <AccountCardCorner
              profileOpen={state.profileOpen}
              owner={owner}
              ownerTab={ownerTab}
              currentFamily={currentFamily}
              account={account}
              accounts={accounts}
              signIn={menu.signIn}
              auth={auth}
              onToggleProfile={() => dispatch({ type: "toggleProfile" })}
              onCloseProfile={() => dispatch({ type: "setProfileOpen", open: false })}
              onPickAccount={(routeId) => {
                dispatch({ type: "setProfileOpen", open: false });
                focusRoute(fieldElement, "person", "an account picked on the card: back to the search field", {
                  preventScroll: true,
                });
                accounts.pick(routeId);
              }}
              onShowRoute={showRoute}
              onOpenAdd={onOpenAdd}
              onCloseMenu={close}
            />
            <SearchIcon size={14} />
            <input
              ref={fieldRef}
              type="search"
              aria-label={t("picker.search")}
              placeholder={t("picker.search")}
              autoComplete="off"
              spellCheck={false}
              value={state.query}
              aria-activedescendant={state.col === 1 && hl >= 0 ? `acpmux-cols-model-${hl}` : undefined}
              onChange={(event) => {
                dispatch({ type: "setQuery", query: event.target.value });
>>>>>>> theirs
              }}
            />
          </div>
          <div className="acpmux-cols-strips">
            <hr className="acpmux-cols-sep" />
          </div>
          <div className="acpmux-cols-lists">
            <HarnessRail
              tabs={tabs}
              shownTab={shownTab}
              shown={shown}
              currentFamily={currentFamily}
              query={state.query}
              focused={state.col === 0 && state.railKeys}
              used={used}
              activeTabId={state.tab}
              onSelectTab={(index) => showTab(index)}
              onDropTab={dropTab}
              onAddHarness={
                families.onAddHarness
                  ? () => {
                      close();
                      families.onAddHarness?.();
                    }
                  : undefined
              }
            />
            <ModelListColumn
              modelsListElement={modelsListElement}
              onListElement={setModelsListElement}
              setup={setup}
              shown={shown}
              shownTab={shownTab}
              list={list}
              groups={groups}
              rows={rows}
              twins={twins}
              stars={families.stars}
              query={state.query}
              tab={state.tab}
              hl={hl}
              focused={state.col === 1}
              locked={locked}
              used={used}
              marksKey={marksKey}
              isChosen={isChosen}
              isRunning={isRunning}
              onPickModel={pickModel}
              onListCommand={modelListCommand}
              onCloseMenu={close}
              TitleText={InstantTitleSpan}
            />
          </div>
          <ModelSettingsColumn
            focus={focus}
            focused={state.col === 2}
            locked={locked}
            focusOff={focusOff}
            canLandEffort={canLandEffort}
            ladder={ladder}
            offers={offers}
            runningOffer={runningOffer}
            fastShown={fastShown}
            setting={setting}
            activeTuneKey={resolvedTuneKey}
            used={used}
            currentModel={current}
            currentFamily={currentFamily}
            onPickLevel={pickLevel}
            onPickOffer={pickOffer}
            onToggleFast={toggleFast}
          />
        </div>
        {menu.updates ? (
          <HarnessUpdatesSection
            updates={menu.updates}
            onOwnUpdate={close}
            firstAction={setUpdateActionNode}
            onFirstKeyDown={(event) => {
              if (event.key !== "ArrowUp") return;
              event.preventDefault();
              focusRoute(fieldElement, "person", "arrow up from updates: return to search field", {
                preventScroll: true,
              });
            }}
          />
        ) : (
          menu.update && (
            <>
              <hr className="acpmux-cols-sep" />
              <div className="acpmux-cols-update">
                <span>{menu.update.text}</span>
                <Button
                  bare
                  ref={setUpdateActionNode}
                  type="button"
                  className="acpmux-cols-update-action"
                  onKeyDown={(event) => {
                    if (event.key !== "ArrowUp") return;
                    event.preventDefault();
                    focusRoute(fieldElement, "person", "arrow up from update button: return to search field", {
                      preventScroll: true,
                    });
                  }}
                  onClick={() => {
                    menu.update?.run();
                    close();
                  }}
                >
                  {t("harness.update")}
                </Button>
              </div>
            </>
          )
        )}
      </div>
    </Popover>
  );
}
