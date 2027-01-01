// The model button's menu as columns (Lucas 2026-11-03, the omni picker's "Col · Profile"), left to
// right in the order choices narrow: harness rail (Starred, then each model family), the family's
// models, then the shown model's settings (effort levels, Fast). An avatar above the rail, like a
// browser's profile button, shows the family's account with the family's mark at its corner; a click
// opens a card that switches it.
// A click on a model, level, provider or account applies at once and the menu stays open, as the Fast
// switch, a star, the search and the rail do; a press outside or Escape closes it
// (https://github.com/manaflow-ai/cmux/issues/50998: "the model picker should not disappear until i
// click outside of it"). Return and a digit land the highlighted row and close it, as does a control
// that hands off to another surface (Add account, Sign in, Install, Add harness, Update, a launch-only
// harness). Left/Right move between columns, Up/Down within one; arrows only move the highlight.
import { observeElementResize, observeElementsResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { HarnessUpdateDismissButton, HarnessUpdatesSection } from "./HarnessUpdates";
import React, { useCallback, useContext, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { WaitSpinner } from "./conversation/WaitSpinner";
import { AgentMark } from "../shared/AgentMark";
import { Button } from "../../ui/Button";
import { Popover, type UiVirtualAnchor } from "../../ui/Popover";
import { tooltipProps } from "./shortcuts";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { focusRoute } from "../../ui/focusRoute";
import { DrivenList, DrivenRow } from "../../ui/DrivenList";
import { asPlainKey, useListKeys } from "../../ui/useListKeys";
import type { ListCommand } from "../../ui/keyStyle";
import { isMousePress } from "../../ui/pressRelease";
import { useOpenSide } from "../../ui/openSide";
import { AddAccountPanel } from "./lazyScreens";
import { signsInInPlace } from "./localAccountSignIn";
import { mergeScopedTargetAuth, resolveQuickTabAuth } from "./modelPickerState";
import {
  builtinConnectionIdForFamily,
  defaultAccountLabel,
  useAccountEmails,
  useAccountLabels,
} from "../../pages/shared/accountLabels";
import { SearchIcon } from "./ComposerPickers";
import { useSignIn } from "./signIn";
import { nearestLevel, reasoningChoices, type Choice } from "./composerPickerModel";
import { isDefaultChoice, modelIdName } from "./defaultChoice";
import { useT } from "./i18n";
import { OnNewTab } from "./newTabComposer";
import { ChatViewParked, registerAccountsOpener, registerAddAccountOpener } from "./pickerOpeners";
import { isModelRouterKind } from "./routerKinds";
import { agentKey } from "../shared/agentKey";
import { agentDisplayName, picksOwnModel } from "./agents";
import { authLoginText, authText, canSessionLogin, UNKNOWN_AUTH, type SessionAuth } from "./sessionAuth";
import {
  signInName,
  useChatAccounts,
  type ChatAccount,
  mergePickerAccounts,
  type MergedPickerAccountGroup,
} from "./chatAccounts";
import { QuickModelMenu, StarIcon, UsedMark } from "./QuickModelMenu";
import { ClaudeConnectRow } from "./ClaudeConnectRow";
import { droppedOrder, orderTabs, setModelPickerOrder, useModelPickerOrder } from "./modelPickerOrder";
import { startRailDrag } from "./railReorder";
import { CHAT_COLUMN } from "./modelPickerLayout";
import { heldRanks, inHeldOrder } from "./pickerHeldOrder";
import { startPopupResize, type PopupResizeAxes } from "../../ui/popupResizeDrag";
import {
  effortColumnWidth,
  type EffortLabel,
  fitMenuHeight,
  MODEL_MENU_MIN_HEIGHT,
  MODEL_MENU_MIN_WIDTH,
  menuNameFont,
  nameLineWidth,
  naturalMenuWidth,
  setModelMenuHeight,
  setModelMenuWidth,
  type TuneShape,
  tuneMetrics,
  useModelMenuHeight,
  useModelMenuWidth,
} from "./modelMenuWidth";
import {
  familyTabs,
  heldTab,
  initialOf,
  isAntigravityRoute,
  leadRoute,
  menuSizeNames,
  runsOffers,
  searchGroups,
  symbolOf,
  twinRows,
  useAccountList,
  type QuickFamily,
  type QuickMenu,
  type QuickModel,
  otherTabRoutes,
} from "./quickModelMenuModel";
import { RESIZE_HANDLE_PROPS } from "../../scrollers";
import { ModelRowWindow } from "./ModelRowWindow";
import "./quickModelColumns.css";

type Column = 0 | 1 | 2;

/// A settings-column row: an effort level, a provider of a model several serve, or Fast mode.
type TuneRow =
  | { kind: "level"; choice: Choice }
  | { kind: "offer"; offer: QuickModel & { provider: string } }
  | { kind: "fast" };

/// The Starred tab's id when the picker sends none (nothing starred yet).
const STARRED_TAB = "\u0000starred";

/// What an account glyph draws: an account's initial, a key for an API key, or a person for
/// the harness's own login.
type Face = { id: string; name: string; glyph?: "key" | "person" };

function faceOf(account: ChatAccount | undefined, fallback: string): Face {
  // A sign-in acpmux names by email (a Google account for Antigravity or Gemini CLI) draws its
  // initial, so two accounts look different (Leo, 2026-11-30: "i have a couple google accounts").
  if (!account)
    return { id: fallback, name: fallback, ...(fallback.includes("@") ? {} : { glyph: "person" as const }) };
  return { id: account.id, name: account.name, ...(account.kind === "direct-api-key" ? { glyph: "key" } : {}) };
}

const UserIcon = ({ size = 14 }: { size?: number }) => (
  <svg
    width={size}
    height={size}
    viewBox="0 0 14 14"
    fill="none"
    stroke="currentColor"
    strokeWidth="1.35"
    strokeLinecap="round"
    aria-hidden="true"
  >
    <circle cx="7" cy="4.6" r="2.3" />
    <path d="M2.6 12c.7-2.2 2.2-3.3 4.4-3.3s3.7 1.1 4.4 3.3" />
  </svg>
);

const KeyIcon = ({ size = 14 }: { size?: number }) => (
  <svg
    width={size}
    height={size}
    viewBox="0 0 14 14"
    fill="none"
    stroke="currentColor"
    strokeWidth="1.35"
    strokeLinecap="round"
    aria-hidden="true"
  >
    <circle cx="4.8" cy="7" r="2.5" />
    <path d="M7.3 7H12M10.2 7v1.8" />
  </svg>
);

function AccountTile({ face }: { face?: Face }) {
  return (
    <span className="acpmux-cols-acct-tile" aria-hidden="true">
      {!face || face.glyph === "person" ? (
        <UserIcon size={12} />
      ) : face.glyph === "key" ? (
        <KeyIcon size={12} />
      ) : (
        initialOf(face.name)
      )}
    </span>
  );
}

const CheckIcon = () => (
  <svg width="12" height="12" viewBox="0 0 14 14" aria-hidden="true">
    <path
      d="M2.6 7.3 5.6 10.2 11.4 4"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.7"
      strokeLinecap="round"
      strokeLinejoin="round"
    />
  </svg>
);

const PlusIcon = ({ size = 12 }: { size?: number }) => (
  <svg width={size} height={size} viewBox="0 0 12 12" aria-hidden="true">
    <path d="M6 2v8M2 6h8" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
  </svg>
);

const BackIcon = () => (
  <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
    <path
      d="M7.5 2.5 4 6l3.5 3.5"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
    />
  </svg>
);

const ChevronRightIcon = () => (
  <svg
    className="acpmux-cols-profile-chev"
    viewBox="0 0 12 12"
    width="12"
    height="12"
    fill="none"
    stroke="currentColor"
    strokeWidth="1.5"
    strokeLinecap="round"
    strokeLinejoin="round"
    aria-hidden="true"
  >
    <path d="M4.5 2.5 8 6 4.5 9.5" />
  </svg>
);

/// Marks a scrolling column with `data-fade-top`/`data-fade-bottom` for edges with more rows past them,
/// so CSS fades that edge.
function readFades(list: HTMLElement) {
  const scrollHeight = list.scrollHeight;
  const clientHeight = list.clientHeight;
  const scrollTop = list.scrollTop;
  const more = scrollHeight - clientHeight > 1;
  return {
    list,
    top: more && scrollTop > 1,
    bottom: more && scrollTop + clientHeight < scrollHeight - 1,
  };
}

function writeFades(snap: { list: HTMLElement; top: boolean; bottom: boolean }) {
  if (snap.list.hasAttribute("data-fade-top") !== snap.top) snap.list.toggleAttribute("data-fade-top", snap.top);
  if (snap.list.hasAttribute("data-fade-bottom") !== snap.bottom)
    snap.list.toggleAttribute("data-fade-bottom", snap.bottom);
}

function markFades(list: HTMLElement) {
  writeFades(readFades(list));
}

function markFadesAll(lists: HTMLElement[]) {
  const snaps = lists.map(readFades);
  for (const snap of snaps) writeFades(snap);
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

export function QuickModelColumns(props: QuickSurfaceProps) {
  const { families } = props.menu;
  if (!families) return <QuickModelMenu {...props} />;
  return <Columns {...props} menu={{ ...props.menu, families }} />;
}

/// Whether `chip` sits in a row packed to its end (justify-content flex-end), where its start moves with
/// its width. display: contents rows and wrappers hugging the chip (content box = chip width; New Tab's
/// wrapper has end padding past the pill, newtab/screen.css) defer to their parent. Computed padding is
/// CSS px but rects are zoomed, so padding takes the rect's scale: row rect width over computed
/// border-box width.
function rowPackedToEnd(chip: HTMLElement): boolean {
  const view = chip.ownerDocument.defaultView;
  let child: HTMLElement = chip;
  for (let row = chip.parentElement; row && view; row = row.parentElement) {
    const style = view.getComputedStyle(row);
    if (style.display === "contents") continue;
    const edges =
      (Number.parseFloat(style.paddingLeft) || 0) +
      (Number.parseFloat(style.paddingRight) || 0) +
      (Number.parseFloat(style.borderLeftWidth) || 0) +
      (Number.parseFloat(style.borderRightWidth) || 0);
    const drawn = row.getBoundingClientRect().width;
    const width = Number.parseFloat(style.width);
    const box = style.boxSizing === "border-box" ? width : width + edges;
    const scale = box > 0 ? drawn / box : 1;
    if (drawn - edges * scale - child.getBoundingClientRect().width <= 1) {
      child = row;
      continue;
    }
    if (!style.display.includes("flex")) return false;
    return ["flex-end", "end", "right"].includes(style.justifyContent);
  }
  return false;
}

/// The rows the menu's default height has room for (fitMenuHeight): six levels and Fast.
const DEFAULT_TUNE_SHAPE: TuneShape = { rows: 6, captions: 0, fast: true };

/// A query as the hand-pick check compares it: spaces and case do not make another query.
const typedKey = (text: string) => text.trim().replace(/\s+/g, " ").toLowerCase();
/// A row without the level and Fast a search put on it.
function withoutChoice(model: QuickModel): QuickModel {
  const { effort: _effort, fast: _fast, ...base } = model;
  return base;
}

function rectWithVertical(horizontal: DOMRect, vertical: DOMRect): DOMRect {
  if (typeof DOMRect === "function") {
    return new DOMRect(horizontal.left, vertical.top, horizontal.width, vertical.height);
  }
  return {
    x: horizontal.left,
    y: vertical.top,
    left: horizontal.left,
    top: vertical.top,
    right: horizontal.right,
    bottom: vertical.bottom,
    width: horizontal.width,
    height: vertical.height,
    toJSON: () => ({
      x: horizontal.left,
      y: vertical.top,
      left: horizontal.left,
      top: vertical.top,
      right: horizontal.right,
      bottom: vertical.bottom,
      width: horizontal.width,
      height: vertical.height,
    }),
  } as DOMRect;
}

function makeVirtualAnchor(state: QuickModelAnchorState, _bump: number): UiVirtualAnchor {
  return {
    getBoundingClientRect: () => state.readRect(),
    get contextElement() {
      return state.chip ?? undefined;
    },
  };
}

class QuickModelAnchorState {
  button: HTMLButtonElement | null = null;
  trigger: HTMLButtonElement | null = null;
  pinned: { rect: DOMRect; width: number; height: number } | undefined = undefined;

  get chip(): HTMLButtonElement | null {
    return this.button ?? this.trigger;
  }

  setElements(button: HTMLButtonElement | null, trigger: HTMLButtonElement | null): void {
    this.button = button;
    this.trigger = trigger;
  }

  syncTrigger(trigger: HTMLButtonElement | null, open: boolean): void {
    this.trigger = trigger;
    if (!open) this.pinned = undefined;
  }

  syncVertical(chip: HTMLButtonElement | null): boolean {
    const pin = this.pinned;
    if (!chip || !pin) return false;
    const rect = chip.getBoundingClientRect();
    if (
      rect.width > 0 &&
      rect.height > 0 &&
      (Math.abs(rect.top - pin.rect.top) > 0.5 || Math.abs(rect.bottom - pin.rect.bottom) > 0.5)
    ) {
      this.pinned = { ...pin, rect: rectWithVertical(pin.rect, rect) };
      return true;
    }
    return false;
  }

  readRect(): DOMRect {
    const chip = this.chip;
    const view = chip?.ownerDocument.defaultView;
    const size = { width: view?.innerWidth ?? 0, height: view?.innerHeight ?? 0 };
    const rect =
      chip?.getBoundingClientRect() ??
      (typeof DOMRect === "function"
        ? new DOMRect()
        : ({
            x: 0,
            y: 0,
            left: 0,
            top: 0,
            right: 0,
            bottom: 0,
            width: 0,
            height: 0,
            toJSON: () => ({}),
          } as DOMRect));
    const pin = this.pinned;
    if (pin && pin.width === size.width && pin.height === size.height) {
      if (
        rect.width > 0 &&
        rect.height > 0 &&
        (Math.abs(rect.top - pin.rect.top) > 0.5 || Math.abs(rect.bottom - pin.rect.bottom) > 0.5)
      ) {
        const moved = rectWithVertical(pin.rect, rect);
        this.pinned = { rect: moved, ...size };
        return moved;
      }
      return pin.rect;
    }
    this.pinned = rect.width > 0 ? { rect, ...size } : undefined;
    return rect;
  }
}

function TuneRow({
  checked,
  disabled,
  highlighted,
  lit = false,
  kind = "radio",
  title,
  onPick,
  children,
}: {
  checked: boolean;
  disabled: boolean;
  highlighted: boolean;
  lit?: boolean;
  kind?: "radio" | "switch";
  title?: string;
  onPick: () => void;
  children: React.ReactNode;
}) {
  return (
    <DrivenRow
      kind={kind}
      aria-checked={checked}
      aria-disabled={disabled ? true : undefined}
      className="acpmux-cols-row"
      data-hl={highlighted ? "" : undefined}
      // The level or Fast a search named: Enter lands it (`named`).
      data-named={lit ? "" : undefined}
      title={title}
      onPick={onPick}
    >
      {children}
    </DrivenRow>
  );
}

function Columns({
  open,
  onOpenChange,
  trigger: triggerRef,
  chip,
  menu,
  children,
}: QuickSurfaceProps & { menu: QuickMenu & { families: NonNullable<QuickMenu["families"]> } }) {
  const t = useT();
  const newTab = useContext(OnNewTab);
  const { open: sideOpen, setOpen: setSideOpen, side } = useOpenSide(triggerRef, newTab ? "bottom" : "top", 280);
  if (sideOpen !== open) setSideOpen(open);
  // On close the keyboard goes: after a pick, to the picker (which focuses the prompt); otherwise to the
  // chip once the popup has gone (after a pointerup's focus), unless the press focused something else.
  // Each open counts one: a menu reopened before the chip takes focus (⌘⌃M right after Escape) keeps it
  // in its search field.
  const opens = useRef(0);
  const returnCleanup = useRef<(() => void) | undefined>(undefined);
  useEffect(() => {
    return () => {
      returnCleanup.current?.();
      returnCleanup.current = undefined;
    };
  }, []);
  useLayoutEffect(() => {
    if (open) {
      opens.current += 1;
      returnCleanup.current?.();
      returnCleanup.current = undefined;
    }
  }, [open]);
  // The menu's button is read each time the popup is placed: a composer can remount its controls row as
  // the menu opens, and an element read once has no box (the menu went to New Tab's top left).
  const buttonRef = useRef<HTMLButtonElement | null>(null);
  // A pick of another model (with level, Fast or provider) lands at once; its check shows until the
  // session reports the model (the Fast switch keeps the menu open on it).
  type Pending = { model: QuickModel; viaSearch: boolean };
  const [pending, setPendingState] = useState<Pending>();
  const pendingRef = useRef<Pending | undefined>(undefined);
  useLayoutEffect(() => {
    pendingRef.current = pending;
  }, [pending]);
  const setPending = (next: Pending | undefined) => {
    pendingRef.current = next;
    setPendingState(next);
  };
  const returnToChip = () => {
    returnCleanup.current?.();
    returnCleanup.current = undefined;
    const chip = buttonRef.current ?? triggerRef.current;
    const closedAt = opens.current;
    const doc = chip?.ownerDocument;
    const view = doc?.defaultView;
    if (!chip || !doc || !view) return;
    // A page with no frames (a test DOM) waits a task instead.
    const hasRaf = typeof view.requestAnimationFrame === "function";
    const frame = (run: () => void) => (hasRaf ? view.requestAnimationFrame(run) : view.setTimeout(run, 0));
    const cancelHandle = (handle: number | ReturnType<typeof view.setTimeout> | undefined) => {
      if (handle === undefined) return;
      if (hasRaf) view.cancelAnimationFrame(handle as number);
      else view.clearTimeout(handle as ReturnType<typeof view.setTimeout>);
    };
    let first: number | ReturnType<typeof view.setTimeout> | undefined;
    let second: number | ReturnType<typeof view.setTimeout> | undefined;
    let done = false;
    let stopVisibility: (() => void) | undefined;
    const cancel = () => {
      cancelHandle(first);
      first = undefined;
      cancelHandle(second);
      second = undefined;
    };
    const cleanup = () => {
      done = true;
      stopVisibility?.();
      stopVisibility = undefined;
      cancel();
      if (returnCleanup.current === cleanup) returnCleanup.current = undefined;
    };
    const schedule = () => {
      if (done || first !== undefined || second !== undefined || isPageHidden(doc)) return;
      first = frame(() => {
        first = undefined;
        if (done || isPageHidden(doc)) return;
        second = frame(() => {
          second = undefined;
          if (done || isPageHidden(doc)) return;
          cleanup();
          if (opens.current !== closedAt) return;
          const active = doc.activeElement;
          if (!active || active === doc.body || active.closest(".acpmux-cols")) chip.focus({ preventScroll: true });
        });
      });
    };
    returnCleanup.current = cleanup;
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancel();
      else schedule();
    }, doc);
    schedule();
  };
  /// `back`: a key closed the menu (Escape, Return, a digit), so focus returns to the chip. A press
  /// elsewhere keeps the focus it gave.
  const finish = (next: boolean, back = false) => {
    if (!next && !pendingRef.current && back) returnToChip();
    onOpenChange(next);
  };
  const press = usePopoverTrigger(open, finish);
  // The chip's edge that stays put as its name changes. In a row packed to its end (the chat's quiet row)
  // the chip's start moves, so the menu lines up with its end and never jumps.
  // A chip in the end half of its chat column lines up with its end too (New Tab spreads its chips): start
  // alignment overflowed the column, the positioner shifted it back, and a resize moved it, since the drag
  // pins a start alignment's edges (Lucas 2026-11-25: "ensure the anchor of the menu is always the same
  // and only size changes").
  const [align, setAlign] = useState<"start" | "end">("start");
  useLayoutEffect(() => {
    const chip = buttonRef.current ?? triggerRef.current;
    if (!open || !chip) return;
    const doc = chip.ownerDocument;
    const measureAlign = () => {
      if (isPageHidden(doc)) return false;
      const box = chip.getBoundingClientRect();
      const column = doc.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
      const left = column?.left ?? 0;
      const right = column?.right ?? doc.defaultView?.innerWidth ?? box.right;
      const endHalf = box.left + box.width / 2 > (left + right) / 2;
      setAlign(rowPackedToEnd(chip) || endHalf ? "end" : "start");
      return true;
    };
    if (measureAlign()) return undefined;
    let stopVisibility: (() => void) | undefined;
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      if (measureAlign()) {
        stopVisibility?.();
        stopVisibility = undefined;
      }
    }, doc);
    return () => {
      stopVisibility?.();
    };
  }, [open, triggerRef]);
  // The menu stays horizontally put where it opened: a pick renames the chip, and a changed name
  // never slides the menu sideways under the pointer. Vertical moves (e.g. a composer top strip or
  // attachment shifting the chip's row) always re-anchor so the menu never covers the model chip.
  const [anchorState] = useState(() => new QuickModelAnchorState());
  const [anchorBump, setAnchorBump] = useState(0);
  useLayoutEffect(() => {
    anchorState.syncTrigger(triggerRef.current, open);
  }, [open, anchorState, triggerRef]);
  const syncVerticalAnchor = useCallback(() => {
    if (anchorState.syncVertical(buttonRef.current ?? triggerRef.current)) {
      setAnchorBump((n) => n + 1);
    }
  }, [anchorState, triggerRef]);
  useLayoutEffect(() => {
    if (!open) return;
    const chip = buttonRef.current ?? triggerRef.current;
    const box = chip?.closest<HTMLElement>(".nt-box, .acpmux-composer-box");
    const composer = chip?.closest<HTMLElement>(".nt-composer, .acpmux-composer");
    if (!chip || (!box && !composer)) return;
    return observeElementsResize([box, composer], syncVerticalAnchor);
  }, [open, triggerRef, syncVerticalAnchor]);
  const anchor = useMemo<UiVirtualAnchor>(() => makeVirtualAnchor(anchorState, anchorBump), [anchorState, anchorBump]);
  const { families, current, effort, fast, auth, search, setup } = menu;
  const account = menu.ownModel ? undefined : menu.account;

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
  const [accountView, setAccountView] = useState<"closed" | "accounts" | "add">("closed");
  const [addReturnTo, setAddReturnTo] = useState<"accounts" | "models">("accounts");
  const [addPending, setAddPending] = useState(false);
  const [pendingOpenView, setPendingOpenView] = useState<"add" | "accounts" | null>(null);
  const parked = useContext(ChatViewParked);
  const accountsOpen = accountView !== "closed";
  const signInCtx = useSignIn();
  const [targetAuthMap, setTargetAuthMap] = useState<Record<string, SessionAuth>>({});
  const targetAuthEpoch = `${signInCtx?.authEpoch ?? 0}:${signInCtx?.authRefresh ?? 0}`;
  const checkedAuthRef = useRef<{ epoch: string; ids: Set<string> }>({ epoch: "", ids: new Set() });
  useEffect(() => {
    const read = signInCtx?.readSessionAuth;
    const health = signInCtx?.harnessAuth;
    if (!open || !read || !health) return;
    if (checkedAuthRef.current.epoch !== targetAuthEpoch) {
      checkedAuthRef.current = { epoch: targetAuthEpoch, ids: new Set() };
      setTargetAuthMap({});
    }
    const unknownIds = families.list
      .map((family) => family.id)
      .filter((id) => health[id] === "unknown" && !checkedAuthRef.current.ids.has(id));
    if (unknownIds.length === 0) return;
    let live = true;
    for (const id of unknownIds) {
      void read({ target: { harness: id } }, false).then(
        (reply) => {
          if (!live) return;
          checkedAuthRef.current.ids.add(id);
          setTargetAuthMap((prev) => {
            const merged = mergeScopedTargetAuth(prev, id, reply);
            return merged.changed ? merged.next : prev;
          });
        },
        () => {
          if (!live) return;
          checkedAuthRef.current.ids.add(id);
          setTargetAuthMap((prev) => {
            const merged = mergeScopedTargetAuth(prev, id, UNKNOWN_AUTH);
            return merged.changed ? merged.next : prev;
          });
        },
      );
    }
    return () => {
      live = false;
    };
  }, [open, families.list, signInCtx?.readSessionAuth, signInCtx?.harnessAuth, targetAuthEpoch]);
  // The running model's level or Fast shows at once, until the session reports its own.
  const [held, setHeld] = useState<{ key: string; effort?: string; fast?: boolean }>();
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
  const sizeHold = useRef<(() => void) | null>(null);
  const popupRef = useRef<HTMLElement | null>(null);
  const [popupNode, setPopupNode] = useState<HTMLElement | null>(null);
  // Column fades follow scroll, size (menu grows, window shrinks) and rows (tab or search). Observers go
  // with the body on close.
  const fadeWatch = useRef<(() => void) | null>(null);
  const scrollFadeFrames = useRef(new Map<HTMLElement, number>());
  const scheduleMarkFades = useCallback((list: HTMLElement) => {
    if (scrollFadeFrames.current.has(list)) return;
    const win = list.ownerDocument.defaultView;
    if (win?.requestAnimationFrame) {
      const id = win.requestAnimationFrame(() => {
        scrollFadeFrames.current.delete(list);
        if (list.isConnected) markFades(list);
      });
      scrollFadeFrames.current.set(list, id);
    } else {
      markFades(list);
    }
  }, []);
  const cancelScrollFades = useCallback(() => {
    for (const [el, id] of scrollFadeFrames.current) {
      el.ownerDocument.defaultView?.cancelAnimationFrame?.(id);
    }
    scrollFadeFrames.current.clear();
  }, []);
  const bodyRef = useCallback(
    (body: HTMLDivElement | null) => {
      fadeWatch.current?.();
      fadeWatch.current = null;
      cancelScrollFades();
      if (!body || typeof MutationObserver === "undefined") return;
      const lists = [...body.querySelectorAll<HTMLElement>(".acpmux-cols-list, .acpmux-cols-tune-scroll")];
      const all = () => markFadesAll(lists);
      const stopResize = observeElementsResize(lists, () => {
        const snaps = lists.map(readFades);
        return () => {
          for (const snap of snaps) writeFades(snap);
        };
      });
      const rows = new MutationObserver(all);
      for (const list of lists) {
        rows.observe(list, { childList: true });
      }
      all();
      fadeWatch.current = () => {
        stopResize();
        rows.disconnect();
        cancelScrollFades();
      };
    },
    [cancelScrollFades],
  );
  const frameRef = useCallback((frame: HTMLDivElement | null) => {
    sizeHold.current?.();
    sizeHold.current = null;
    const popup = frame?.parentElement;
    popupRef.current = popup ?? null;
    // The portal mounts after the open render's effects: measure and size it now.
    setPopupNode(popup ?? null);
    if (!frame || !popup) return;
    // Width is set elsewhere (longest name of every tab, or the person's own, modelMenuWidth.ts); only
    // height is held here.
    const doc = frame.ownerDocument;
    let active = true;
    let pending = false;
    let height = 0;
    const stopResize = observeElementResize(frame, () => {
      // A person's height (heightOf), a drag in progress, or an inline account panel sets its own height.
      if (!active || frame.style.height || frame.dataset.panel !== "models") return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const box = frame.getBoundingClientRect();
      if (box.height > height) {
        const nextHeight = box.height;
        const nextMinHeight = `min(${nextHeight}px, var(--acpmux-cols-max-height), var(--available-height, var(--acpmux-cols-max-height)))`;
        // Never past the frame's own cap: min-height beats max-height.
        return () => {
          if (!active || frame.style.height || frame.dataset.panel !== "models") return;
          height = nextHeight;
          frame.style.minHeight = nextMinHeight;
        };
      }
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active || hidden || !pending) return;
      pending = false;
      if (frame.style.height || frame.dataset.panel !== "models") return;
      const box = frame.getBoundingClientRect();
      if (box.height > height) {
        height = box.height;
        frame.style.minHeight = `min(${height}px, var(--acpmux-cols-max-height), var(--available-height, var(--acpmux-cols-max-height)))`;
      }
    }, doc);
    sizeHold.current = () => {
      active = false;
      stopVisibility();
      stopResize();
    };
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
  const planWidthOf = useCallback(
    (popup: HTMLElement | null | undefined): (() => void) | undefined => {
      if (!popup || dragging.current) return undefined;
      const available = "var(--available-width, calc(100vw - 24px))";
      const column = popup.ownerDocument.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
      if (column && column.width <= 0) return undefined;
      const room = column ? `min(${Math.max(0, column.width - 10)}px, ${available})` : available;
      const nextMinWidth = `min(${ownWidth ? `${MODEL_MENU_MIN_WIDTH}px` : "var(--acpmux-cols-min-width)"}, ${room})`;
      const nextWidth = ownWidth ? `min(${ownWidth}px, ${room})` : natural ? `min(${natural.width}em, ${room})` : "";
      const nextMaxWidth = ownWidth ? room : `min(40em, ${room})`;
      return () => {
        if (dragging.current) return;
        popup.style.minWidth = nextMinWidth;
        popup.style.width = nextWidth;
        popup.style.maxWidth = nextMaxWidth;
      };
    },
    [ownWidth, natural],
  );
  const widthOf = useCallback((popup: HTMLElement | null | undefined) => planWidthOf(popup)?.(), [planWidthOf]);
  // Menu height: the person's own (drag on the edge away from the chip), else its rows' height up to the
  // stylesheet's cap; never past the popup's room.
  const ownHeight = useModelMenuHeight();
  const heightOf = useCallback(
    (popup: HTMLElement | null | undefined) => {
      const frame = popup?.querySelector<HTMLElement>(":scope > .acpmux-cols-frame");
      if (!popup || !frame || dragging.current) return;
      if (accountsOpen) {
        const baseHeight = ownHeight ?? natural?.height;
        if (accountView === "add") {
          const capped = "min(380px, var(--available-height, 380px))";
          delete frame.dataset.fitHeight;
          popup.style.maxHeight = capped;
          frame.style.height = "";
          frame.style.minHeight = "";
          frame.style.maxHeight = capped;
          return;
        }
        const capped = "min(348px, var(--available-height, 348px))";
        delete frame.dataset.fitHeight;
        popup.style.maxHeight = capped;
        frame.style.height = "";
        frame.style.minHeight = baseHeight ? `min(${baseHeight}px, var(--available-height, ${baseHeight}px))` : "";
        frame.style.maxHeight = capped;
        return;
      }
      popup.style.maxHeight = "";
      if (ownHeight) {
        const size = `min(${ownHeight}px, var(--available-height, ${ownHeight}px))`;
        delete frame.dataset.fitHeight;
        frame.style.minHeight = "";
        frame.style.height = size;
        frame.style.maxHeight = size;
        return;
      }
      // Default: the tallest effort column whole, search row to Fast (fitMenuHeight), never past the room;
      // before measuring, the stylesheet's cap.
      if (natural?.height) {
        const size = `min(${natural.height}px, var(--available-height, ${natural.height}px))`;
        // The measured default, also readable where the style's min() is not (a test, an inspector).
        frame.dataset.fitHeight = String(natural.height);
        frame.style.minHeight = "";
        frame.style.height = size;
        frame.style.maxHeight = size;
        return;
      }
      delete frame.dataset.fitHeight;
      frame.style.minHeight = "";
      frame.style.height = "";
      frame.style.maxHeight = "";
    },
    [ownHeight, natural, accountsOpen, accountView],
  );
  useLayoutEffect(() => heightOf(popupRef.current), [heightOf, popupNode]);

  // The Starred tab is always the rail's first, also before anything is starred.
  const starredText = t("picker.starred");
  const list = useMemo<QuickFamily[]>(
    () =>
      families.list.some((family) => family.starred)
        ? families.list
        : [{ id: STARRED_TAB, name: starredText, starred: true, models: [], more: [] }, ...families.list],
    [families.list, starredText],
  );
  // Every model name the models column can show (each tab's models and Legacy ones; not providers, which
  // the effort column lists): the default width fits the widest (Lucas 2026-11-11: "the size of the
  // widest model name available to the user"), measured as the menu opens.
  const names = useMemo(() => menuSizeNames(list), [list]);
  // A face loading after the menu opened (UI font, fallback first) changes name widths; the canvas
  // measured the fallback. Each finished font load measures again, so the default width never depends on
  // font readiness.
  const [fontLoads, setFontLoads] = useState(0);
  useEffect(() => {
    const fonts = open ? popupNode?.ownerDocument.fonts : undefined;
    if (!fonts) return;
    const loaded = () => setFontLoads((count) => count + 1);
    fonts.addEventListener("loadingdone", loaded);
    let live = true;
    if (fonts.status !== "loaded") void fonts.ready.then(() => live && loaded());
    return () => {
      live = false;
      fonts.removeEventListener("loadingdone", loaded);
    };
  }, [open, popupNode]);
  const namesKey = `${names.join("\u0000")}\u0001${fontLoads}`;
  // Every row the effort column can show for every model of every tab (catalog levels, Ultracode where
  // the harness offers it, the running chat's levels, providers, Fast): the column takes the widest once,
  // so it never moves as the highlight changes model (effortColumnWidth).
  const { effortLabels, effortKey } = useMemo(() => {
    const texts = new Set<string>();
    const providers = new Set<string>();
    for (const choice of effort?.levels ?? []) if (!isDefaultChoice(choice)) texts.add(choice.name);
    let anyFast = !!fast;
    const visitModel = (family: QuickFamily, model: QuickFamily["models"][number]) => {
      if (model.canFast) anyFast = true;
      if (model.efforts?.length) {
        const levels = reasoningChoices(
          model.efforts.map((value) => ({ value })),
          { efforts: model.efforts, ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}) },
          t,
        );
        for (const choice of levels) texts.add(choice.name);
        if (family.ultracode && model.efforts.includes("xhigh")) texts.add(t("effort.level.ultracode"));
      }
      if ((model.offers?.length ?? 0) > 1)
        for (const offer of model.offers ?? []) providers.add(offer.provider ?? offer.name);
    };
    for (const family of list) {
      for (const model of family.models) visitModel(family, model);
      for (const model of family.more) visitModel(family, model);
    }
    const labels: EffortLabel[] = [];
    const labelTexts: string[] = [];
    for (const text of texts) {
      labels.push({ text, mark: "check" });
      labelTexts.push(text);
    }
    for (const text of providers) {
      labels.push({ text, mark: "check", provider: true });
      labelTexts.push(text);
    }
    if (anyFast) {
      const fastText = t("picker.chipFast");
      labels.push({ text: fastText, mark: "switch" });
      labelTexts.push(fastText);
    }
    // Sorted like the names: the rail's order is not the column's width.
    labelTexts.sort();
    return { effortLabels: labels, effortKey: labelTexts.join("\u0000") };
  }, [list, effort?.levels, fast, t]);
  useLayoutEffect(() => {
    const doc = popupNode?.ownerDocument;
    let active = true;
    let pending = false;
    if (doc && isPageHidden(doc)) {
      pending = true;
    } else {
      widthOf(popupNode);
    }
    const column = doc?.querySelector(CHAT_COLUMN);
    if (!column || !doc) return;
    const stopResize = observeElementResize(column, () => {
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const commit = planWidthOf(popupNode);
      if (!commit) return;
      return () => {
        if (active) commit();
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active || hidden || !pending) return;
      pending = false;
      widthOf(popupNode);
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      stopResize();
    };
  }, [widthOf, planWidthOf, popupNode]);
  const shown =
    list.find((family) => family.id === tab) ??
    list.find((family) => family.id === families.current) ??
    list.find((family) => !family.starred);
  // The person's tab order (modelPickerOrder.ts): Starred first, then theirs, then the rest.
  const order = useModelPickerOrder();
  const tabs = useMemo(
    () =>
      orderTabs(
        familyTabs(list).map((tab) => ({ ...tab, starred: tab.routes.some((route) => route.starred) })),
        order,
      ),
    [list, order],
  );
  /// A drag dropped tab `key` at `to` among the movable tabs: that is the order now.
  const dropTab = (key: string, to: number) =>
    setModelPickerOrder(
      droppedOrder(
        order,
        tabs.filter((tab) => !tab.starred).map((tab) => tab.key),
        key,
        to,
      ),
    );
  const shownTab = tabs.find((entry) => entry.routes.some((route) => route.id === shown?.id));
  // The shown tab of a harness whose models have not come asks for them now (`checksOnShow`): once
  // per opening per harness, never for tabs not shown.
  const checkedOnShow = useRef(new Set<string>());
  useEffect(() => {
    if (!open) {
      checkedOnShow.current.clear();
      return;
    }
    if (query || !shown?.checksOnShow || !shown.logIn || checkedOnShow.current.has(shown.id)) return;
    checkedOnShow.current.add(shown.id);
    shown.logIn();
  }, [open, query, shown]);
  // A setup shows under its own harness's tab only (the person, 2026-12-13: oh-my-pi's install showed
  // over Prime Intellect's Install); a menu handed one setup of its own (`setup`) shows it.
  const shownSetup = shown?.setup ?? setup;
  const found = useMemo(() => (query && search ? search.find(query) : undefined), [query, search]);
  const currentFamilyId = families.current;
  const groups = useMemo(
    () => (found ? searchGroups(found, list, currentFamilyId) : undefined),
    [found, list, currentFamilyId],
  );
  // The list: a search's matches under their family's name, else the tab's models, then Legacy ones.
  const fresh: QuickModel[] = groups
    ? groups.flatMap((group) => group.rows)
    : shown
      ? [...shown.models, ...shown.more]
      : [];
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
  const [heldOrders, setHeldOrders] = useState<Map<string, Map<string, number>>>(() => new Map());
  if (!open && heldOrders.size > 0) setHeldOrders(new Map());
  const heldTabId = !groups && open && shown ? shown.id : undefined;
  let heldOrder = heldTabId !== undefined ? heldOrders.get(heldTabId) : undefined;
  if (heldTabId !== undefined && !heldOrder && fresh.length > 0) {
    heldOrder = heldRanks(fresh, rowKey);
    const nextHeldOrders = new Map(heldOrders);
    nextHeldOrders.set(heldTabId, heldOrder);
    setHeldOrders(nextHeldOrders);
  }
  const rows: QuickModel[] = heldOrder ? inHeldOrder(fresh, heldOrder, rowKey) : fresh;
  // Rows listed twice under one name (two routes of one model) show their model id under the name, so
  // variants read apart (Lawrence 2026-11-05). One pass; `rows` is rebuilt each render.
  const twins = twinRows(groups ?? [{ id: "", name: "", rows }]);
  const runningIndex = rows.findIndex(isRunning);
  // A started chat's pick of another harness's model, held for its next message (forkHold.ts): its row is
  // checked and the settings column shows the held effort and Fast.
  const heldFor = families.held;
  const isHeld = (model: QuickModel) =>
    !!heldFor && model.family === heldFor.family && heldFor.id !== undefined && model.id === heldFor.id;
  const heldIndex = heldFor ? rows.findIndex(isHeld) : -1;
  // What a started chat ran carries the "used here" mark (UsedMark), also while another is held.
  const used = families.used;

  // Reset on open, in render: the composer re-renders while open (a streaming reply), and an effect on
  // the families would discard the tab and typed filter.
  const [wasOpen, setWasOpen] = useState(open);
  if (open !== wasOpen) {
    setWasOpen(open);
    if (open) {
      // A held pick of another harness opens on its tab (the menu shows what the next message runs). Else
      // the chat's tab on its opening route (leadRoute): a New Tab on a Gemini CLI that cannot start opens on
      // Antigravity, as a tab click does.
      const currentTab = familyTabs(list).find((tab) => tab.routes.some((route) => route.id === families.current));
      const first =
        heldTab(families) ??
        (currentTab ? leadRoute(currentTab, families.current).id : families.current) ??
        list.find((family) => !family.starred)?.id;
      setTab(first);
      setQuery("");
      setCol(1);
      setRailKeys(false);
      setTuneKeys(false);
      setTuneHl(0);
      if (pendingOpenView === "add") {
        setPendingOpenView(null);
        setAddReturnTo("models");
        setAccountView("add");
      } else if (pendingOpenView === "accounts") {
        setPendingOpenView(null);
        setAccountView("accounts");
      } else {
        setAccountView("closed");
      }
      setAddPending(false);
      setModelHl(-1);
      setHeld(undefined);
      setPendingState(undefined);
      setChosenLevel(undefined);
      setHandPicked(undefined);
      setFastOffFor(undefined);
    } else {
      setAccountView("closed");
      setAddPending(false);
    }
  }
  // A harness change under an open menu (a New Tab's chat on another harness, a switch landing) moves the menu to that harness's tab; otherwise it showed the old tab and models (cmux#55750). A streaming reply keeps the harness, so tab and filter stay. A switch this menu made landing on Starred keeps Starred (Lucas 2026-11-28: the row flew in from the search row).
  const [seenCurrent, setSeenCurrent] = useState(families.current);
  if (families.current !== seenCurrent) {
    setSeenCurrent(families.current);
    const pickedHere = !!pending && pending.model.family === families.current && !!shown?.starred && !query;
    if (open && families.current) {
      if (!pickedHere) setTab(heldTab(families) ?? families.current);
      setCol(1);
      setModelHl(-1);
      setHeld(undefined);
      setPendingState(undefined);
      setChosenLevel(undefined);
      setHandPicked(undefined);
      setFastOffFor(undefined);
    }
  }

  // Until arrows or pointer move it, the running model's row is shown, else the first: the settings column never sits empty.
  // A locked Cloud tab (no connection) shows its first model's levels and Fast muted, keeping the local picker's size.
  const locked = !query && !!shown?.locked;
  const firstIndex = locked && rows.length > 0 ? 0 : rows.findIndex((model) => !model.disabled);
  // The chat's own tab with no row for the running model (catalog not loaded, or lacking a newer model) still shows the session's levels and Fast. The first row never stands in: Fast there landed that model (Leo 2026-11-20: Fast on a Codex chat "turned it to terra").
  // A session that has not named its model yet is the same case (#48444: a level switched the model).
  const sessionRow: QuickModel | undefined =
    runningIndex < 0 && families.current && (current || effort || fast) && (!shown || shown.id === families.current)
      ? { id: current ?? "", name: current ? modelIdName(current, t) : "", family: families.current }
      : undefined;
  // A search leads with its first match (typing puts the highlight on it), which Enter lands. With no
  // search, the held row, then the running row.
  const hl =
    modelHl >= 0 && modelHl < rows.length
      ? modelHl
      : heldIndex >= 0
        ? heldIndex
        : runningIndex >= 0
          ? runningIndex
          : sessionRow && !query
            ? -1
            : firstIndex;
  const focus = hl >= 0 ? rows[hl] : sessionRow;
  /// The row the session's controls apply to: the running model's, or the stand-in.
  const runs = (model: QuickModel) => (sessionRow !== undefined && model === sessionRow) || isRunning(model);
  const focusRuns = !!focus && runs(focus);
  // The running model's levels are the session's; another model's are its catalog's, with Ultracode last where its harness offers it (QuickFamily.ultracode), so a merely shown model lists it too (Lucas 2026-11-11).
  const sessionLevels = effort?.levels.filter((choice) => !isDefaultChoice(choice)) ?? [];
  const ultracodeFamilies = useMemo(
    () => new Set(families.list.filter((family) => family.ultracode).map((family) => family.id)),
    [families.list],
  );
  const levelsOf = (model: QuickModel): Choice[] => {
    if (model.efforts?.length === 0) return [];
    // When the live session reports levels, those are authoritative for the running model; if the
    // session has not reported an effort option yet (reattaching, resuming, or switching), fall
    // back to the model's catalog/probed efforts instead of showing Reasoning: None.
    if (runs(model) && sessionLevels.length > 0) return sessionLevels;
    if (!model.efforts) return [];
    const levels = reasoningChoices(
      model.efforts.map((value) => ({ value })),
      { efforts: model.efforts, ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}) },
      t,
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
  // Only the shown model's own levels (the person, 2026-12-14, on Grok's Opus 5.5 drawn with other models'
  // Minimal, None and Extra High dimmed: "we should just not show it in the reasoning, if it is not an
  // available effort to pick"). The column's fixed default height keeps its size as the highlight moves.
  const ladder = ownLadder;
  // The key includes the names' font, so density, Text Size or font changes re-measure on next open; a loading web font re-measures once loaded.
  // The effort column is measured from a level row: with none shown, the width is kept and re-measured when one draws.
  const tuneHasLevels = ladder.length > 0;
  // One fixed default height in every chat (Lucas 2026-11-12: "we should have a default fixed height"): search row, six levels (Low to Ultracode) and Fast, measured from drawn rows so it follows density and text size. More levels scroll between heading and Fast; providers scroll under the levels. An edge drag sets the person's own height.
  // The size an opening first draws at is the size it keeps (cmux#83634: the menu resized itself while
  // open). Names, levels and fonts that change while it is open (a pick the session answers with other
  // levels, another harness's catalog landing, a web font loading, a first level row drawing after an
  // opening on a model with none) are measured at the next opening, never under the pointer. Only the
  // person's own Text Size, density or interface size (the names' font) measures an open menu again.
  const sizedOpening = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    if (!open) {
      sizedOpening.current = undefined;
      return;
    }
    const font = menuNameFont(modelsList.current);
    if (sizedOpening.current !== undefined && sizedOpening.current === font) return;
    const key = `${namesKey}\u0001${effortKey}\u0001${font}`;
    if (natural?.key === key) {
      sizedOpening.current = font;
      return;
    }
    const tune = modelsList.current
      ?.closest(".acpmux-cols-body")
      ?.querySelector<HTMLElement>(":scope > .acpmux-cols-tune");
    const measuredEffort = effortColumnWidth(effortLabels, tune);
    const metrics = tuneMetrics(tune);
    const measuredHeight = metrics ? fitMenuHeight(DEFAULT_TUNE_SHAPE, metrics) : undefined;
    // Settled only on this opening's own measures, so the next opening measures again what this one could not.
    const settled = (measuredEffort !== undefined && measuredHeight !== undefined) || effortLabels.length === 0;
    // A part this opening cannot measure (no level row drawn yet) keeps the last opening's meanwhile.
    const effortWidth = measuredEffort ?? natural?.effort;
    const height = measuredHeight ?? natural?.height;
    const width = naturalMenuWidth(names, modelsList.current, effortWidth);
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
    if (width && em > 0) sizedOpening.current = font;
  }, [
    open,
    names,
    namesKey,
    effortLabels,
    effortKey,
    natural?.key,
    natural?.effort,
    natural?.height,
    popupNode,
    tuneHasLevels,
  ]);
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
  const setting = focus ? shownFor(focus) : undefined;
  const picked = setting?.picked;
  const named = setting?.named;
  const level = setting?.effort;
  const levelChosen = !!setting?.chosen;
  const fastOn = !!setting?.fast;
  const canLandEffort = focusRuns ? !!effort || menu.inlineEffort === true : menu.inlineEffort === true;
  const offers = focus?.offers && focus.offers.length > 1 ? focus.offers : [];
  const runningOffer = picked
    ? focus?.offers?.find((offer) => keyOf(offer) === keyOf(picked))
    : focus?.offers?.find((offer) => offer.id === current && focus.family === families.current);
  const fastShown = focus ? (focusRuns ? !!fast : !!focus.canFast) : false;
  // A model the harness cannot start takes no level, provider or Fast.
  const focusOff = !!focus?.disabled;
  /// The row with the check: the pick made here, else another harness's held model, else the running one.
  const isChosen = (model: QuickModel) =>
    pending
      ? keyOf(model) === keyOf(pending.model) || !!model.offers?.some((o) => keyOf(o) === keyOf(pending.model))
      : heldFor
        ? isHeld(model)
        : isRunning(model);
  const tuneRows: TuneRow[] = [
    ...ladder.map((choice) => ({ kind: "level" as const, choice })),
    ...offers.map((offer) => ({ kind: "offer" as const, offer })),
    ...(fastShown ? [{ kind: "fast" as const }] : []),
  ];

  useRowInView(railList, tab);

  const close = () => finish(false, true);
  /// A row's star takes no room: on hover it shows at the row's end if name and check leave room, else replaces the check (or draws over the name's end on a row without one) (Lucas 2026-11-11: "instead of reserving space for the star ... replace the checkmark with the star on hover"). A name the star would cover shows its tooltip at once ("instantly show the hidden name if the star hides it"). Rows are measured (reads, then writes) when rows or column width change, so marks are set before the pointer arrives.
  const planStarRooms = useCallback((list: HTMLElement | null): (() => void) | undefined => {
    if (!list) return undefined;
    const marks = [...list.querySelectorAll<HTMLElement>(".acpmux-cols-row")].flatMap((row) => {
      const star = row.querySelector<HTMLElement>(":scope > .acpmux-cols-star");
      if (!star) return [];
      const check = row.querySelector<HTMLElement>(":scope > .acpmux-cols-check");
      const text = row.querySelector<HTMLElement>(":scope > :is(.acpmux-cols-name, .acpmux-cols-text)");
      const name = text?.matches(".acpmux-cols-name") ? text : text?.querySelector<HTMLElement>(".acpmux-cols-name");
      if (!text) return [{ row, name, cover: undefined }];
      // From the name's own width, not where the row draws it: a check moved to the end (data-star-cover="check") must not change the answer, or a widened menu never brings it back.
      const style = row.ownerDocument.defaultView?.getComputedStyle(row);
      const end = row.getBoundingClientRect().right - Number.parseFloat(style?.paddingRight ?? "0");
      const gap = Number.parseFloat(style?.columnGap ?? "0") || 0;
      const mark = check?.firstElementChild?.getBoundingClientRect().width ?? 0;
      // Every other mark in the row's flow between name and check (a "New" tag, the used mark).
      const view = row.ownerDocument.defaultView;
      let between = 0;
      for (const child of row.children) {
        if (child === text || child === check || child === star || !(child instanceof HTMLElement)) continue;
        const childStyle = view?.getComputedStyle(child);
        if (childStyle?.position === "absolute" || childStyle?.display === "none") continue;
        between += gap + child.getBoundingClientRect().width;
      }
      // A check after the name keeps two gaps clear of the star, or they read as one mark (Lucas 2026-11-11: "we do not want to allow this"); short of that the check moves to the star's place and the star replaces it on hover.
      const need =
        text.getBoundingClientRect().left +
        nameLineWidth(name ?? text) +
        between +
        (mark ? gap + mark + gap * 2 : 0) +
        star.getBoundingClientRect().width;
      const cover = need <= end ? undefined : mark ? "check" : "name";
      return [{ row, name, cover }];
    });
    return () => {
      for (const { row, name, cover } of marks) {
        if (cover) row.dataset.starCover = cover;
        else delete row.dataset.starCover;
        if (name) name.toggleAttribute("data-tooltip-force", cover === "name");
      }
    };
  }, []);
  const markStarRooms = useCallback((list: HTMLElement | null) => planStarRooms(list)?.(), [planStarRooms]);
  // The drawn rows are marked as they draw (ModelRowWindow onShown) and as their checks move; here, as the
  // column's width changes.
  const marksKey = `${rows.map((model) => `${model.family}\u0000${model.id}`).join("\u0001")}\u0002${pending ? keyOf(pending.model) : ""}\u0002${current ?? ""}`;
  useLayoutEffect(() => {
    const list = modelsListElement;
    if (!open || !list) return;
    const doc = list.ownerDocument;
    let active = true;
    let pending = false;
    const stopResize = observeElementResize(list, () => {
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const commit = planStarRooms(list);
      if (!commit) return;
      return () => {
        if (active) commit();
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active || hidden || !pending) return;
      pending = false;
      planStarRooms(list)?.();
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      stopResize();
    };
  }, [open, modelsListElement, planStarRooms]);
  // Edge and corner drags share one frame update and pin the sides nearest the chip (ui/popupResizeDrag.ts, as in every composer dropdown).
  const startResize = (event: React.PointerEvent<HTMLDivElement>, axes: PopupResizeAxes) => {
    const popup = popupRef.current;
    const content = popup?.querySelector<HTMLElement>(":scope > .acpmux-cols-frame");
    if (!popup || !content) return;
    const doc = popup.ownerDocument;
    const view = doc.defaultView;
    const column = doc.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
    const box = popup.getBoundingClientRect();
    startPopupResize(event, {
      popup,
      content,
      axes,
      fromEnd: align === "end",
      fromTop: side === "top",
      least: { width: MODEL_MENU_MIN_WIDTH, height: MODEL_MENU_MIN_HEIGHT },
      bound: {
        left: (column?.left ?? 0) + 5,
        right: (column?.right ?? view?.innerWidth ?? box.right) - 5,
        top: 5,
        bottom: (view?.innerHeight ?? box.bottom) - 5,
      },
      onStart: () => {
        dragging.current = true;
      },
      onEnd: (size) => {
        dragging.current = false;
        if (axes !== "height") {
          if (size.width !== undefined) setModelMenuWidth(size.width);
          widthOf(popup);
        }
        if (axes !== "width") {
          if (size.height !== undefined) setModelMenuHeight(size.height);
          else heightOf(popup);
        }
      },
    });
  };
  /// Lands `model` at once with a level and Fast set exactly (never copied from a searched row). The menu stays open, showing any harness setup progress.
  const hold = (model: QuickModel, choice: { effort?: string; fast?: boolean }) => {
    if (model.disabled) return;
    const base = withoutChoice(model);
    const pick: Pending = {
      // Fast off is named too: a chat with no session holds the Fast the column showed (ComposerPickers `combo`).
      model: {
        ...base,
        ...(choice.effort ? { effort: choice.effort } : {}),
        ...(choice.fast !== undefined ? { fast: choice.fast } : {}),
      },
      viaSearch: !!query,
    };
    setPending(pick);
    if (pick.viaSearch && menu.search) menu.search.pick(pick.model);
    else menu.families.onPick(pick.model);
  };
  /// Lands `row` as the settings column shows it (`next`): nothing when that is what already runs or is
  /// held. A settings click (`byHand`) on the running model goes through the session's level and Fast;
  /// anything else lands as one pick, which on the running model drops a held fork pick or another pick here.
  /// The Fast a pick of `row` names: on, or off only where the column showed the switch (a row with no
  /// Fast says nothing about the chat's Fast, #48444).
  const fastNamed = (row: QuickModel, on: boolean) =>
    on ? true : (runs(row) ? !!fast : !!row.canFast) ? false : undefined;
  const land = (row: QuickModel, next: Shown, byHand = false) => {
    if (row.disabled) return;
    const target = next.model;
    // A pick lands a level inline (`inlineEffort`); a settings click on the running model, through the session
    // (or via `onModelEffort` when the session has not reported its live effort option yet).
    const canLand =
      runs(row) && byHand
        ? !!effort || menu.inlineEffort === true
        : menu.inlineEffort === true || (runs(row) && !!effort);
    // A held pick with no level keeps none: the column's carried level is no choice.
    const lands = canLand && (next.chosen || !next.picked) ? next.effort : undefined;
    const pendingHere = !!pending && keyOf(target) === keyOf(pending.model);
    const rowHeld = held?.key === keyOf(row) ? held : undefined;
    const now = runs(target)
      ? {
          effort: rowHeld?.effort ?? (pendingHere ? pending?.model.effort : undefined) ?? effort?.current,
          fast: rowHeld?.fast ?? ((pendingHere && !!pending?.model.fast) || !!fast?.checked),
        }
      : { effort: next.picked?.effort, fast: !!next.picked?.fast };
    const same = (lands === undefined || lands === now.effort) && next.fast === now.fast;
    if (runs(target) && byHand) {
      if (same) return;
      setHeld({ ...rowHeld, key: keyOf(row), ...(lands ? { effort: lands } : {}), fast: next.fast });
      if (pendingHere) setPending(undefined);
      if (lands && lands !== now.effort) {
        if (effort) effort.onPick(lands);
        else menu.onModelEffort?.(target.id, lands);
      }
      if (fast && next.fast !== now.fast) fast.onChange(next.fast);
      return;
    }
    // The running model with a fork pick held or another picked here lands back, as the column shows it.
    if (runs(target) && (heldFor || (pending && !pendingHere))) {
      if ((lands === undefined || lands === effort?.current) && next.fast === !!fast?.checked) {
        setPending(undefined);
        menu.families.onPick(withoutChoice(target));
      } else hold(target, { ...(lands ? { effort: lands } : {}), fast: fastNamed(row, next.fast) });
      return;
    }
    if (same && (runs(target) || (next.picked && keyOf(next.picked) === keyOf(target)))) return;
    if (next.fast && fastOffFor === keyOf(row)) setFastOffFor(undefined);
    hold(target, { ...(lands ? { effort: lands } : {}), fast: fastNamed(row, next.fast) });
    // Fast switched off on this row before its pick: the chat's own Fast goes off too (a pick never turns it off).
    if (fastOffFor === keyOf(row) && !next.fast && target.family === families.current && fast?.checked)
      fast.onChange(false);
  };
  const pickModel = (index: number) => {
    const model = rows[index];
    if (!model || model.disabled) return;
    setModelHl(index);
    setTuneHl(0);
    land(model, shownFor(model));
  };
  /// The hand picks under this query on the highlighted row, kept when another setting is picked by hand.
  const handHere = () => {
    const at = { query: typedKey(query), key: focusKey };
    return handPicked?.key === at.key && handPicked.query === at.query ? handPicked : at;
  };
  /// A carried level is no choice: only a row pick lands it, not the Fast switch or a provider.
  const noCarried = (shown: Shown): Shown => (shown.chosen ? shown : { ...shown, effort: undefined });
  const pickLevel = (value: string) => {
    if (!focus || !setting || focusOff || !canLandEffort) return;
    setChosenLevel(value);
    setHandPicked({ ...handHere(), level: true });
    land(focus, { ...setting, effort: value, chosen: true }, true);
  };
  /// Fast is a switch, also when it lands another model with Fast.
  const toggleFast = () => {
    if (!focus || !setting || focusOff) return;
    setHandPicked({ ...handHere(), fast: true });
    // Off on a merely shown model: nothing lands; its pick lands without Fast.
    if (fastOn && !picked && !focusRuns) return setFastOffFor(focusKey);
    land(focus, { ...noCarried(setting), fast: !fastOn }, true);
  };
  /// A provider of the shown model keeps the level and Fast shown.
  const pickOffer = (offer: QuickModel) => {
    if (!focus || !setting || focusOff) return;
    land(focus, { ...noCarried(setting), model: offer });
  };
  const runTune = (index: number) => {
    const row = tuneRows[index];
    if (!row) return;
    if (row.kind === "level") return pickLevel(row.choice.id);
    if (row.kind === "offer") return pickOffer(row.offer);
    return toggleFast();
  };
  /// Starts a launch-only route and closes. A refused launch (signed out, needs setup) leaves the menu open, never a closed menu with nothing started.
  const launchRoute = (id: string): boolean => {
    if (families.onLaunch?.(id) === false) return false;
    close();
    return true;
  };
  /// A rail tab: a family whose one route only starts its harness starts it, as the old rail did.
  const showTab = (index: number) => {
    const entry = tabs[index];
    if (!entry) return;
    const family = leadRoute(entry, families.current);
    if (entry.routes.length === 1 && family.launch && !family.note && launchRoute(family.id)) return;
    setTab(family.id);
    setQuery("");
    setAccountView("closed");
    setAddPending(false);
    setTuneHl(0);
    setModelHl(-1);
  };
  /// Arrows only show a tab: a launch-only one starts on click, never on a pass.
  const moveTab = (index: number) => {
    const entry = tabs[index];
    if (!entry) return;
    setTab(leadRoute(entry, families.current).id);
    setQuery("");
    setAccountView("closed");
    setAddPending(false);
    setTuneHl(0);
    setModelHl(-1);
  };
  // A pick in the card's Harness section stays on the card, which now shows that harness's accounts.
  const showRoute = (route: QuickFamily) => {
    if (route.launch && !route.note && launchRoute(route.id)) return;
    setTab(route.id);
    setQuery("");
    setModelHl(-1);
  };

  const columnKeys = (event: React.KeyboardEvent<HTMLDivElement>) => {
    // ⌘1 to ⌘9 pick a row like 1 to 9, also during a search (where a bare digit is text).
    const commandDigit = event.metaKey && !event.ctrlKey && !event.altKey && /^[1-9]$/.test(event.key);
    if ((event.metaKey && !commandDigit) || event.ctrlKey || event.altKey || event.nativeEvent.isComposing) return;
    // A focused button (avatar, card row, star) keeps its own Return and Space.
    if (event.target !== field.current && event.target !== event.currentTarget && event.target !== modelsList.current)
      return;
    const step = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
    const clamp = (n: number, length: number) => Math.max(0, Math.min(length - 1, n));
    if (step) {
      event.preventDefault();
      if (col === 0) {
        setRailKeys(true);
        const at = tabs.findIndex((entry) => entry === shownTab);
        moveTab(clamp(at + step, tabs.length));
      } else if (col === 1) {
        // Down past the last model reaches the update footer, as the list menu did.
        if (step > 0 && updateAction.current && (rows.length === 0 || hl === rows.length - 1)) {
          updateAction.current.focus();
          updateAction.current.scrollIntoView?.({ block: "nearest" });
          return;
        }
        if (rows.length) setModelHl(clamp((hl < 0 ? (step > 0 ? -1 : rows.length) : hl) + step, rows.length));
        setTuneHl(0);
      } else {
        setTuneKeys(true);
        setTuneHl((index) => clamp(index + step, tuneRows.length));
      }
      return;
    }
    // Left and Right edit a typed search; on an empty field they move between columns.
    if ((event.key === "ArrowLeft" || event.key === "ArrowRight") && !query) {
      event.preventDefault();
      const next = (event.key === "ArrowLeft" ? Math.max(0, col - 1) : Math.min(2, col + 1)) as Column;
      setCol(next);
      setRailKeys(next === 0);
      setTuneKeys(next === 2);
      return;
    }
    if (event.key === "Enter") {
      event.preventDefault();
      // A launch-only tab reached by arrows starts its harness on Return, like a click.
      const launchOnly = shownTab?.routes.length === 1 && shown?.launch && !shown.note ? shown : undefined;
      if (launchOnly && (col === 0 || rows.length === 0)) {
        if (families.onLaunch?.(launchOnly.id) !== false) onOpenChange(false);
        return;
      }
      // Return commits: it lands the highlighted row and closes the menu.
      if (col === 2 && tuneKeys) runTune(tuneHl);
      // The highlighted row lands as the settings column shows it (`land`).
      else if (col === 1 && focus && setting && focus !== sessionRow) land(focus, setting);
      close();
      return;
    }
    // 1 to 9 on an empty field pick the tab's rows, as in the list menu.
    if ((commandDigit || !query) && /^[1-9]$/.test(event.key)) {
      const index = Number(event.key) - 1;
      if (!rows[index]) return;
      event.preventDefault();
      pickModel(index);
      close();
    }
  };

  // `app.keyStyle`. The field keeps typing: Emacs' Ctrl-N/P act as arrows, and Vim's Esc (Emacs' Ctrl-G) hands the keyboard to the model list, where (modelListCommand) j/k, gg/G, l, h are arrows, Home, End, Return, Left; / returns to the field; Esc is the menu's.
  const fieldKeys = useListKeys({
    onCommand: (command, _native, pressed) => {
      const event = pressed as React.KeyboardEvent<HTMLDivElement>;
      if (command === "list.next" || command === "list.previous")
        return columnKeys(asPlainKey(event, command === "list.next" ? "ArrowDown" : "ArrowUp"));
      if (command !== "list.leave" || !modelsList.current) return false;
      setCol(1);
      focusRoute(modelsList.current, "person", "key style list key", { preventScroll: true });
    },
  });
  const keyDown = (event: React.KeyboardEvent<HTMLDivElement>) => {
    if (accountsOpen) return;
    if (event.target === field.current) fieldKeys(event);
    if (!event.defaultPrevented) columnKeys(event);
  };
  const modelListCommand = (command: ListCommand, event: React.KeyboardEvent<HTMLDivElement>): boolean | void => {
    const key: Partial<Record<ListCommand, string>> = {
      "list.next": "ArrowDown",
      "list.previous": "ArrowUp",
      "list.open": "Enter",
      "list.back": "ArrowLeft",
    };
    if (command === "list.first" || command === "list.last") {
      if (rows.length) setModelHl(command === "list.first" ? 0 : rows.length - 1);
      return;
    }
    if (command === "list.search")
      return void focusRoute(field.current, "person", "key style list key", { preventScroll: true });
    const plain = key[command];
    if (!plain) return false;
    columnKeys(asPlainKey(event, plain));
  };

  // The avatar: the account of the harness whose model the settings column shows (also on Starred and in a search), else the tab's, else the chat's. On the chat's own harness it is the chat's route (account); on another, the tab's route. A signed-out harness shows an empty ring offering sign-in.
  const byId = (id: string | undefined) => (id === undefined ? undefined : list.find((family) => family.id === id));
  // An empty Starred tab shows no model, so no harness owns the corner: a blank person ring.
  const owner =
    (focus && byId(focus.family)) ??
    (shown && !shown.starred ? shown : undefined) ??
    (query ? byId(families.current) : undefined);
  const ownerTab = owner ? tabs.find((entry) => entry.routes.some((route) => route.id === owner.id)) : undefined;
  const otherRoutes = otherTabRoutes(ownerTab, owner?.id);
  const hasOtherRoutes = otherRoutes.length > 0;
  const onChatTab = owner?.id === families.current;
  const chatAccountList = useAccountList(open, account, owner?.accountFamily ?? account?.family);
  // On a chat, another harness's accounts are that harness's own list (the one a New Tab reads), so
  // every account shows and a pick sets the account its chats start on. Without it the view had
  // only that harness's CLI login, which read as the one account.
  const otherHarness = !!account?.sessionId && !onChatTab && !!account.accounts.listFamily;
  const harnessAccountList = useAccountList(
    open && otherHarness,
    otherHarness ? { accounts: account.accounts } : undefined,
    owner?.accountFamily,
  );
  const accounts = otherHarness ? harnessAccountList : chatAccountList;
  const showAccountsForOwner =
    onChatTab ||
    ((!account?.sessionId || otherHarness) && !!accounts.list && accounts.list.family === owner?.accountFamily);
  const rawActiveAccount = showAccountsForOwner
    ? accounts.list?.accounts.find((choice) => choice.id === accounts.list?.active)
    : undefined;
  // No route bound on the chat's own harness: show the sign-in acpmux reports (SR2, subscription, API key), never a "CLI login" a launcher harness lacks (cmux#63167).
  // Only while the chat is known to be on its default: routes read with none bound (or none to read, a Cloud chat), and no account picked in this opening, whose agent has not reported yet.
  const onDefault = !account || (!!accounts.list && !accounts.list.active && !accounts.picked);
  const signIn = onChatTab && !rawActiveAccount && onDefault ? signInName(menu.signIn) : undefined;
  const authNote = auth ? authText(auth.verdict, t) : undefined;
  // Scope the chat's auth verdict to the harness it actually names, so an expired login on default
  // `claude` never paints onto `claude-sr2` or another tab.
  const authAppliesToOwner =
    onChatTab &&
    !!auth &&
    (!auth.verdict.harness ||
      auth.verdict.harness === owner?.id ||
      auth.verdict.harness === owner?.name ||
      (!!owner && agentDisplayName(owner.id) === auth.verdict.harness && owner.id === agentKey(owner.id)));
  const ownerAuthNote = authAppliesToOwner ? authNote : undefined;
  const ownerHealthAuth = owner
    ? (signInCtx?.harnessAuth?.[owner.id] ??
      (owner.accountFamily ? signInCtx?.harnessAuth?.[owner.accountFamily] : undefined))
    : undefined;
  const ownerTargetAuth = owner ? targetAuthMap[owner.id]?.state : undefined;
  const ownerHasActiveRoute = Boolean(
    (owner?.accountFamily && signInCtx?.activeFamilyRoutes?.has(owner.accountFamily)) ||
    (owner?.id && signInCtx?.activeFamilyRoutes?.has(owner.id)),
  );
  // No harness (empty Starred tab) or one this Mac lacks: no account to open.
  // Chief routes its own turns. It has no picker login, even when a
  // different chat's model menu is currently showing the Chief tab.
  const ownModel = picksOwnModel(owner?.accountFamily) || (onChatTab && menu.ownModel);
  const avatarShown = !ownModel && !!owner && !owner.setUp;
  const routeFace: Face | undefined = hasOtherRoutes && owner ? { id: owner.id, name: owner.name } : undefined;
  // Some harness routes, including Antigravity, have no CLI-login account. Show the route identity in the bubble.
  const ownerFallbackName = owner && (!onChatTab || isAntigravityRoute(owner.id)) ? owner.name : undefined;
  // An entry whose models run on no login of the harness's (the plan's included models) names that, never "CLI login".
  const planAccount = owner?.accountName;
  const shownTargetAuth = shown ? targetAuthMap[shown.id] : undefined;
  const shownHealthAuth = shown
    ? (signInCtx?.harnessAuth?.[shown.id] ??
      (shown.accountFamily ? signInCtx?.harnessAuth?.[shown.accountFamily] : undefined))
    : undefined;
  const shownHasActiveRoute = Boolean(
    (shown?.accountFamily && signInCtx?.activeFamilyRoutes?.has(shown.accountFamily)) ||
    (shown?.id && signInCtx?.activeFamilyRoutes?.has(shown.id)),
  );
  const tabAuth = resolveQuickTabAuth({
    owner,
    shown,
    ownerHealthAuth,
    shownHealthAuth,
    ownerTargetAuth,
    shownTargetAuth,
    ownerHasActiveRoute,
    shownHasActiveRoute,
    planAccount,
    rawActiveAccount,
    signIn,
    hasOtherRoutes,
    authAppliesToOwner,
    sessionAuth: auth?.verdict,
    canRunLogIn: Boolean(signInCtx?.logIn),
    canRunSessionLogin: Boolean(auth?.onLogin),
  });
  const {
    signedOut,
    healthDisconnected,
    authBlockedOwner,
    notConnected,
    shownNeedsLogIn,
    shownLogInCommand,
    shownAwaitsSignIn,
    ownerLogInCommand,
  } = tabAuth;
  useLayoutEffect(() => {
    if (!open) return;
    syncVerticalAnchor();
  }, [
    open,
    menu.current,
    menu.auth?.verdict.state,
    menu.families.current,
    notConnected,
    signedOut,
    syncVerticalAnchor,
  ]);
  const accountLabels = useAccountLabels();
  const accountEmails = useAccountEmails();
  const ownerName = ownerTab?.name ?? owner?.name ?? "";
  // The tab's brand mark when its routes are other products (Gemini for Antigravity, Lucas 2026-11-25), else the route's own.
  const badge = ownerTab?.mark ?? owner?.mark ?? owner?.id;
  const kindLabel = (kind: string | undefined) =>
    kind === "direct-api-key"
      ? t("turn.signIn.keyLabel")
      : kind === "claude-token"
        ? "Setup token"
        : kind === "direct-subscription" ||
            kind === "chatgpt-plan" ||
            kind === "grok-plan" ||
            kind === "copilot-plan" ||
            kind === "kimi-plan"
          ? "Subscription"
          : isModelRouterKind(kind)
            ? t("picker.provider")
            : undefined;
  // Switching and adding accounts both run inline inside the model picker (no modal, no jump to Settings).
  const appAccounts = useChatAccounts();
  const addAccount = account?.accounts.add ?? appAccounts?.add;
  const addFamily = (showAccountsForOwner ? accounts.list?.family : undefined) ?? owner?.accountFamily;
  const canAdd = !!addAccount && !!addFamily;
  const builtinId = builtinConnectionIdForFamily(addFamily);
  const builtinMeta = addFamily ? accounts.list?.builtins?.[addFamily] : undefined;
  const customBuiltinLabel = builtinId ? accountLabels[builtinId]?.trim() : undefined;
  const builtinEmail = builtinMeta?.email?.trim() || (builtinId ? accountEmails[builtinId]?.trim() : undefined);
  const login = customBuiltinLabel || builtinEmail || t("picker.harnessLogin");
  const builtinFace: Face | undefined =
    (customBuiltinLabel || builtinEmail) && builtinId
      ? { id: builtinId, name: customBuiltinLabel || builtinEmail! }
      : undefined;
  const builtinKnownSignedOut =
    healthDisconnected ||
    (!!owner?.note && !!owner.logIn && !owner.logInKeepsOpen) ||
    (authBlockedOwner && !auth?.verdict.routeId);
  const builtinSignedIn =
    builtinMeta?.signedIn !== undefined ? builtinMeta.signedIn : !notConnected && !builtinKnownSignedOut;
  const includeBuiltin = !notConnected && (builtinSignedIn || !accounts.list?.active);
  const mergedGroups: MergedPickerAccountGroup[] =
    showAccountsForOwner && accounts.list
      ? mergePickerAccounts({
          list: accounts.list,
          scope: addFamily ?? owner?.id,
          accountEmails,
          builtinEmail,
          builtinSignedIn,
          includeBuiltin,
        })
      : [];
  const activeGroup = mergedGroups.find((group) => group.anyActive);
  const activeAccount = activeGroup
    ? activeGroup.primary.kind === "route"
      ? activeGroup.primary.account
      : undefined
    : rawActiveAccount;
  const describeGroup = (group: MergedPickerAccountGroup) => {
    const custom = group.members
      .map((member) =>
        member.kind === "route"
          ? accountLabels[member.account.id]?.trim()
          : builtinId
            ? accountLabels[builtinId]?.trim()
            : undefined,
      )
      .find(Boolean);
    const email =
      group.primary.email?.trim() ||
      group.members.map((member) => member.email?.trim()).find(Boolean) ||
      group.email ||
      undefined;
    if (group.primary.kind === "route") {
      const choice = group.primary.account;
      const name = custom || defaultAccountLabel(choice.id, choice.name, email);
      const emailDiffers = !!email && name.trim().toLowerCase() !== email.trim().toLowerCase();
      const kind =
        choice.kind === "direct-api-key" || choice.kind === "claude-token"
          ? kindLabel(choice.kind)
          : kindLabel(choice.kind) === "Subscription"
            ? undefined
            : kindLabel(choice.kind);
      return {
        name,
        detail: emailDiffers ? email : kind,
        kind,
        face: faceOf({ ...choice, name }, name),
        apiKey: choice.kind === "direct-api-key",
      };
    }
    const defaultBuiltin =
      email || signIn || (hasOtherRoutes && owner ? owner.name : (ownerFallbackName ?? t("picker.harnessLogin")));
    const name = custom || defaultBuiltin;
    const emailDiffers = !!email && name.trim().toLowerCase() !== email.trim().toLowerCase();
    const signInDiffers = !!signIn && name.trim().toLowerCase() !== signIn.trim().toLowerCase();
    // No "Default" line: the picker uses the last account picked, so no account is the default.
    const detail = custom && emailDiffers ? email : (custom || email) && signInDiffers ? signIn : undefined;
    const groupFace: Face =
      custom || email
        ? { id: builtinId ?? name, name }
        : signIn
          ? faceOf(undefined, signIn)
          : (routeFace ?? faceOf(undefined, ownerFallbackName ?? login));
    return {
      name,
      detail,
      kind: undefined,
      face: groupFace,
      apiKey: false,
    };
  };
  const activeGroupInfo = activeGroup ? describeGroup(activeGroup) : undefined;
  const fallbackRouteEmail = activeAccount
    ? activeAccount.email?.trim() || accountEmails[activeAccount.id]?.trim() || undefined
    : undefined;
  const fallbackActiveLabel = activeAccount
    ? accountLabels[activeAccount.id]?.trim() ||
      defaultAccountLabel(activeAccount.id, activeAccount.name, fallbackRouteEmail)
    : undefined;
  const shortAccountBrand = addFamily === "claude" ? "Claude" : addFamily === "codex" ? "Codex" : ownerName;
  const emptyAccountLabel = shortAccountBrand ? `No ${shortAccountBrand} account` : t("picker.notSignedIn");
  const face: Face | undefined = planAccount
    ? faceOf(undefined, planAccount)
    : notConnected
      ? undefined
      : activeGroupInfo
        ? activeGroupInfo.face
        : showAccountsForOwner && activeAccount
          ? faceOf({ ...activeAccount, name: fallbackActiveLabel ?? activeAccount.name }, login)
          : builtinFace
            ? builtinFace
            : signIn
              ? faceOf(undefined, signIn)
              : (routeFace ?? faceOf(undefined, ownerFallbackName ?? login));
  const faceName = planAccount
    ? planAccount
    : notConnected
      ? owner?.notInstalled
        ? t("harnesses.notInstalled")
        : ((owner?.logInLabel && !owner.logInKeepsOpen ? owner.note : undefined) ?? emptyAccountLabel)
      : activeGroupInfo
        ? activeGroupInfo.name
        : showAccountsForOwner && activeAccount
          ? (fallbackActiveLabel ?? activeAccount.name)
          : (customBuiltinLabel ??
            builtinEmail ??
            signIn ??
            (hasOtherRoutes && owner ? owner.name : (ownerFallbackName ?? login)));
  const activeKind = activeGroupInfo
    ? activeGroupInfo.kind
    : showAccountsForOwner && activeAccount
      ? kindLabel(activeAccount.kind)
      : undefined;
  const fallbackEmailDiffers =
    !!fallbackRouteEmail && faceName.trim().toLowerCase() !== fallbackRouteEmail.trim().toLowerCase();
  const activeSub = planAccount
    ? undefined
    : activeGroupInfo
      ? activeGroupInfo.detail
      : showAccountsForOwner && activeAccount
        ? fallbackEmailDiffers
          ? fallbackRouteEmail
          : activeKind
        : customBuiltinLabel
          ? (builtinEmail ?? signIn)
          : builtinEmail
            ? signIn
            : undefined;
  const activeApiKey = activeGroupInfo
    ? activeGroupInfo.apiKey
    : showAccountsForOwner && activeAccount?.kind === "direct-api-key";
  const showFooterHarness =
    !!ownerName &&
    faceName !== emptyAccountLabel &&
    !faceName.toLowerCase().startsWith("no ") &&
    ownerName.toLowerCase() !== faceName.toLowerCase() &&
    (faceName.includes("@") || !faceName.toLowerCase().startsWith(ownerName.toLowerCase()));
  const currentFamily = list.find((family) => family.id === (heldTab(families) ?? families.current)) ?? owner;
  const canAddCurrent = !!addAccount && Boolean(accounts.list?.family ?? currentFamily?.accountFamily);
  const openAdd = (from: "accounts" | "models" = "accounts") => {
    if (!addAccount || !addFamily) return;
    setAddReturnTo(from);
    setAddPending(false);
    setAccountView("add");
  };
  const openAddRef = useRef<() => void>(() => {});
  useLayoutEffect(() => {
    openAddRef.current = () => {
      if (open) {
        if (currentFamily && tab !== currentFamily.id) {
          setTab(currentFamily.id);
          setQuery("");
        }
        if (canAddCurrent) {
          setAddReturnTo("models");
          setAddPending(false);
          setAccountView("add");
        } else if (canAdd) {
          openAdd("models");
        }
        return;
      }
      if (!canAddCurrent) return;
      setPendingOpenView("add");
      onOpenChange(true);
    };
  });
  useEffect(() => {
    if (parked || !canAddCurrent) return;
    return registerAddAccountOpener(() => {
      if (buttonRef.current?.closest("[inert]")) return;
      openAddRef.current();
    });
  }, [parked, canAddCurrent]);
  const openAccountsRef = useRef<() => void>(() => {});
  useLayoutEffect(() => {
    openAccountsRef.current = () => {
      if (open) {
        if (currentFamily && tab !== currentFamily.id) {
          setTab(currentFamily.id);
          setQuery("");
        }
        setAddPending(false);
        setAccountView("accounts");
        return;
      }
      setPendingOpenView("accounts");
      onOpenChange(true);
    };
  });
  useEffect(() => {
    if (parked) return;
    return registerAccountsOpener(() => {
      if (buttonRef.current?.closest("[inert]")) return;
      openAccountsRef.current();
    });
  }, [parked]);
  const accountSignIn = account?.accounts.signIn ?? appAccounts?.signIn;
  const accountLogIn = account?.accounts.logIn ?? appAccounts?.logIn;
  const returnToModels = () => {
    setAccountView("closed");
    setAddPending(false);
    const focusField = () =>
      focusRoute(field.current, "person", "returning from inline account view to search field", {
        preventScroll: true,
      });
    if (typeof requestAnimationFrame === "function") requestAnimationFrame(focusField);
    else focusField();
  };
  const closeAdd = () => {
    if (addPending) return;
    if (addReturnTo === "models") returnToModels();
    else setAccountView("accounts");
  };
  /// An account switches in place: the model columns come back at once with the picked account
  /// in the footer, and a failed switch opens the accounts view again with its error.
  // The harness the picker shows now: a failure that lands after the person moved to another tab
  // leaves that tab alone.
  const shownOwner = useRef(owner?.id);
  useLayoutEffect(() => {
    shownOwner.current = owner?.id;
  }, [owner?.id]);
  const pickAccount = async (routeId: string | null) => {
    const pickedOn = owner?.id;
    returnToModels();
    const ok = await accounts.pick(routeId);
    if (!ok && shownOwner.current === pickedOn) setAccountView("accounts");
  };
  // The inline account panel keeps two levels apart: the harnesses of this tab (its routes: transports,
  // launch setups such as `claude-sr2`), then the accounts of the selected harness.
  type Other = {
    key: string;
    face: Face;
    name: string;
    detail?: string;
    apiKey?: boolean;
    disabled?: boolean;
    current?: boolean;
    pick(): void;
  };
  const harnessName = owner?.name ?? ownerName;
  // In the tab's own order, so a pick moves only the check, never the rows.
  const harnessRows: Other[] =
    hasOtherRoutes && owner && ownerTab
      ? ownerTab.routes
          .filter((route) => route.id === owner.id || otherRoutes.includes(route))
          .map((route) => ({
            key: `route:${route.id}`,
            face: { id: route.id, name: route.name },
            name: route.name,
            ...(route.note && route.id !== owner.id ? { detail: route.note } : {}),
            current: route.id === owner.id,
            pick: () => showRoute(route),
          }))
      : [];
  // The shown harness's other merged accounts (email-deduplicated so duplicate CLI + subscription
  // rows collapse into one row backed by the healthiest working method).
  const workspaceOrGlobal = accounts.list?.scope === "workspace" || accounts.list?.scope === "global";
  // One key per group, whichever member a pick uses, so the active row and the same row before the
  // pick keep one place in the frozen order.
  const groupKey = (group: MergedPickerAccountGroup) =>
    group.email
      ? `email:${group.email}`
      : group.primary.kind === "builtin"
        ? "login"
        : `account:${group.primary.routeId}`;
  const others: Other[] =
    showAccountsForOwner && accounts.list
      ? mergedGroups
          .filter((group) => group !== activeGroup)
          .map((group) => {
            const info = describeGroup(group);
            const pickMember =
              workspaceOrGlobal && group.primary.routeId === null
                ? (group.members.find((member) => member.routeId !== null && member.signedIn && member.enabled) ??
                  group.primary)
                : group.primary;
            const disabled = workspaceOrGlobal && pickMember.routeId === null;
            const key = groupKey(group);
            return {
              key,
              face: info.face,
              name: info.name,
              ...(info.detail ? { detail: info.detail } : {}),
              ...(info.apiKey ? { apiKey: true } : {}),
              ...(disabled ? { disabled: true } : {}),
              pick: () => void pickAccount(pickMember.routeId),
            };
          })
      : [];
  // The rows keep the order they had when the menu opened: a pick moves only the check, and the
  // picked account goes first the next time the menu opens.
  const activeKey = activeGroup ? groupKey(activeGroup) : "active";
  const [rowOrder, setRowOrder] = useState<{ family?: string; keys: string[] } | undefined>(undefined);
  let effectiveRowOrder = !open || rowOrder?.family !== addFamily ? undefined : rowOrder;
  if (open && !effectiveRowOrder && showAccountsForOwner && accounts.list) {
    effectiveRowOrder = {
      family: addFamily,
      keys: [...(notConnected ? [] : [activeKey]), ...others.map((other) => other.key)],
    };
  }
  if (effectiveRowOrder !== rowOrder) setRowOrder(effectiveRowOrder);
  const placeOf = (key: string) => {
    const index = effectiveRowOrder?.keys.indexOf(key) ?? -1;
    return index < 0 ? Number.MAX_SAFE_INTEGER : index;
  };
  const accountRowKeys = [...(notConnected ? [] : [activeKey]), ...others.map((other) => other.key)]
    .map((key, index) => ({ key, index }))
    .sort((a, b) => placeOf(a.key) - placeOf(b.key) || a.index - b.index)
    .map((entry) => entry.key);
  // Another harness's list still loading: only the loading row, never its CLI login marked current.
  const harnessLoading = otherHarness && !accounts.list;
  const accountsLoading = (showAccountsForOwner || otherHarness) && !!account && !accounts.list;
  const visibleAccountCount = showAccountsForOwner && accounts.list ? mergedGroups.length : notConnected ? 0 : 1;
  // Add account stays in the footer at every account count, so the footer reads the same everywhere.
  const showDirectFooterAdd = avatarShown && canAdd;
  const addMethodsHint = "Browser, CLI, or API key";
  const addRowLabel =
    signedOut && !accountLogIn
      ? t("picker.useApiKey")
      : harnessRows.length > 0
        ? t("picker.addAccountTo", { harness: harnessName })
        : !notConnected && shortAccountBrand
          ? `Add another ${shortAccountBrand} account`
          : t("picker.addAccount");
  // Claude and Codex support in-place sign-in right inside the model picker: never steal focus
  // to a terminal tab when in-place accountSignIn is available and no session auth banner owns recovery.
  const inPlaceAdd = canAdd && !!accountSignIn && !!addFamily && signsInInPlace(addFamily) && !ownerAuthNote;
  const canSignIn = signedOut && !inPlaceAdd && (!!owner?.logIn || (authAppliesToOwner && !!auth?.onLogin));
  const hasAuthLogin = !!ownerAuthNote && canSessionLogin(auth!.verdict) && !!auth!.onLogin;
  const offerSettingsSignIn = notConnected && !canSignIn && !hasAuthLogin && !ownerAuthNote && canAdd;
  const showAddRow = canAdd && !(offerSettingsSignIn && others.length === 0 && harnessRows.length === 0);
  // Not connected on a harness with no account list of cmux's own (Antigravity, an ACP Registry agent): the
  // footer is its Log in, never a "No <harness> account" whose chevron opened an accounts view with nothing to
  // pick (2026-12-16). Its sign-in runs in place when acpmux signs it in (`localAccountSignIn`), else the
  // harness's own login (`agy acp --login`). Claude and Codex keep their account footer and Add account.
  const terminalLogIn = ownerLogInCommand && signInCtx?.logIn ? signInCtx.logIn : undefined;
  const hasFooterLogIn =
    notConnected &&
    !!owner &&
    !owner.notInstalled &&
    !owner.setUp &&
    !owner.locked &&
    !planAccount &&
    addFamily !== "claude" &&
    addFamily !== "codex" &&
    (inPlaceAdd || !!terminalLogIn);
  const onFooterLogIn = () => {
    if (inPlaceAdd) {
      openAdd("models");
    } else if (terminalLogIn && owner) {
      close();
      terminalLogIn(owner.id, ownerLogInCommand!);
    }
  };
  const openAccountsFromFooter = () => {
    if (offerSettingsSignIn && others.length === 0 && harnessRows.length === 0) {
      openAdd("models");
      return;
    }
    setAccountView("accounts");
  };

  const hasAccountRows =
    !notConnected ||
    others.length > 0 ||
    accountsLoading ||
    (showAccountsForOwner && accounts.switchFailed) ||
    (signedOut && authAppliesToOwner && !ownerAuthNote && !!auth?.onRefresh);

  const emptyAccountsSwap =
    notConnected &&
    others.length === 0 &&
    harnessRows.length === 0 &&
    !accountsLoading &&
    !ownerAuthNote &&
    (canSignIn || offerSettingsSignIn) &&
    !hasAuthLogin;
  const emptyBrand = shortAccountBrand || ownerName || t("picker.account");
  const emptyAccountSub =
    addFamily === "claude"
      ? `Connect a subscription, setup token, or API key to start using ${emptyBrand} models.`
      : addFamily === "codex"
        ? `Connect a ChatGPT account, CLI login, or API key to start using ${emptyBrand} models.`
        : `Connect an account or API key to start using ${emptyBrand} models.`;

  // Inline accounts view rendered directly inside the model picker frame (Quiet Footer Swap).
  const accountsPanel = (
    <div className="acpmux-cols-accounts" data-testid="picker-accounts-panel">
      <header className="acpmux-cols-subhead">
        <Button
          bare
          type="button"
          className="acpmux-cols-back"
          aria-label={t("composer.listBack")}
          onClick={returnToModels}
        >
          <BackIcon />
          <span>Models</span>
        </Button>
        <span className="acpmux-cols-subhead-center">
          {badge && (
            <span className="acpmux-cols-subhead-mark" aria-hidden="true">
              <AgentMark agent={badge} size={14} />
            </span>
          )}
          <span className="acpmux-cols-subhead-label">
            <span className="acpmux-cols-subhead-title">{ownerName || t("picker.account")}</span>
            {ownerName ? " accounts" : ""}
          </span>
        </span>
        <span className="acpmux-cols-subhead-spacer" aria-hidden="true" />
      </header>
      {emptyAccountsSwap ? (
        <div className="acpmux-cols-acct-empty">
          <span className="acpmux-cols-acct-empty-mark" aria-hidden="true">
            {badge ? <AgentMark agent={badge} size={16} /> : <UserIcon size={16} />}
          </span>
          <div className="acpmux-cols-acct-empty-copy">
            <div className="acpmux-cols-acct-empty-title">No {emptyBrand} accounts yet</div>
            <div className="acpmux-cols-acct-empty-sub">{emptyAccountSub}</div>
          </div>
          <Button
            bare
            type="button"
            className="acpmux-cols-signin"
            onClick={() => {
              if (offerSettingsSignIn) {
                openAdd("accounts");
                return;
              }
              if (!owner?.logInKeepsOpen) close();
              if (owner?.logIn) owner.logIn();
              else auth?.onLogin?.();
            }}
          >
            {!offerSettingsSignIn && owner?.logInLabel ? owner.logInLabel : `Add ${emptyBrand} account`}
          </Button>
        </div>
      ) : (
        <div className="acpmux-cols-accounts-body" data-cmux-card-scroll="" data-cmux-scroll-only="">
          {ownerAuthNote && (
            <div className="acpmux-cols-auth">
              <span>{ownerAuthNote}</span>
              {(hasAuthLogin || auth!.onRefresh) && (
                <div className="acpmux-cols-auth-actions">
                  {hasAuthLogin && (
                    <Button
                      bare
                      type="button"
                      className="acpmux-cols-update-action"
                      onClick={() => {
                        close();
                        auth!.onLogin?.();
                      }}
                    >
                      {authLoginText(auth!.verdict, t)}
                    </Button>
                  )}
                  {auth!.onRefresh && (
                    <Button
                      bare
                      type="button"
                      className="acpmux-cols-update-action"
                      onClick={() => auth!.onRefresh?.()}
                    >
                      {t("harnesses.checkAgain")}
                    </Button>
                  )}
                </div>
              )}
            </div>
          )}
          {(canSignIn || offerSettingsSignIn) && !hasAuthLogin && (
            <div className="acpmux-cols-card-cta">
              <Button
                bare
                type="button"
                className="acpmux-cols-signin"
                onClick={() => {
                  if (offerSettingsSignIn) {
                    openAdd("accounts");
                    return;
                  }
                  if (!owner?.logInKeepsOpen) close();
                  if (owner?.logIn) owner.logIn();
                  else auth?.onLogin?.();
                }}
              >
                {!offerSettingsSignIn && owner?.logInLabel
                  ? owner.logInLabel
                  : t("picker.signInTo", { harness: ownerName })}
              </Button>
            </div>
          )}
          {harnessRows.length > 0 && (
            <div className="acpmux-cols-accounts-section" role="group" aria-label={t("picker.harnessSection")}>
              <div className="acpmux-cols-caption">{t("picker.harnessSection")}</div>
              {harnessRows.map((row) => (
                <DrivenRow
                  tabbable
                  key={row.key}
                  kind="button"
                  aria-current={row.current ? true : undefined}
                  className="acpmux-cols-row acpmux-cols-acct-row"
                  data-selected={row.current ? "" : undefined}
                  title={row.detail ? `${row.name} (${row.detail})` : row.name}
                  onPick={() => {
                    if (!row.current) row.pick();
                  }}
                >
                  <AccountTile face={row.face} />
                  <span className="acpmux-cols-acct-main">
                    <span className="acpmux-cols-name">{row.name}</span>
                    {row.detail && <span className="acpmux-cols-acct-sub acpmux-cols-detail">{row.detail}</span>}
                  </span>
                  <span className="acpmux-cols-acct-trail">
                    <span className="acpmux-cols-check">{row.current && <CheckIcon />}</span>
                  </span>
                </DrivenRow>
              ))}
            </div>
          )}
          {harnessRows.length > 0 && hasAccountRows && <hr className="acpmux-cols-sep" />}
          {hasAccountRows && (
            <div className="acpmux-cols-accounts-section" role="group" aria-label={t("picker.account")}>
              {harnessRows.length > 0 && (
                <div className="acpmux-cols-caption">{t("picker.accountsOn", { harness: harnessName })}</div>
              )}
              {accountRowKeys.map((key) => {
                if (key === activeKey && !notConnected) {
                  if (harnessLoading) return null;
                  return (
                    <DrivenRow
                      key={activeKey}
                      tabbable
                      kind="button"
                      aria-current={true}
                      className="acpmux-cols-row acpmux-cols-acct-row"
                      data-current=""
                      data-selected=""
                      title={activeKind ? `${faceName} (${activeKind})` : faceName}
                      onPick={returnToModels}
                    >
                      <AccountTile face={face} />
                      <span className="acpmux-cols-acct-main">
                        <span className="acpmux-cols-name">{faceName}</span>
                        {activeSub && <span className="acpmux-cols-acct-sub">{activeSub}</span>}
                      </span>
                      <span className="acpmux-cols-acct-trail">
                        {activeApiKey && <span className="acpmux-cols-acct-tag">API</span>}
                        <span className="acpmux-cols-check">
                          <CheckIcon />
                        </span>
                      </span>
                    </DrivenRow>
                  );
                }
                const other = others.find((candidate) => candidate.key === key);
                if (!other) return null;
                return (
                  <DrivenRow
                    tabbable
                    key={other.key}
                    kind="button"
                    aria-disabled={other.disabled ? true : undefined}
                    className="acpmux-cols-row acpmux-cols-acct-row"
                    title={other.detail ? `${other.name} (${other.detail})` : other.name}
                    onPick={() => {
                      if (!other.disabled) other.pick();
                    }}
                  >
                    <AccountTile face={other.face} />
                    <span className="acpmux-cols-acct-main">
                      <span className="acpmux-cols-name">{other.name}</span>
                      {other.detail && <span className="acpmux-cols-acct-sub acpmux-cols-detail">{other.detail}</span>}
                    </span>
                    <span className="acpmux-cols-acct-trail">
                      {other.apiKey && <span className="acpmux-cols-acct-tag">API</span>}
                      <span className="acpmux-cols-check" />
                    </span>
                  </DrivenRow>
                );
              })}
              {showAccountsForOwner && accounts.switchFailed && (
                <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                  {t("picker.accountSwitchFailed")}
                </div>
              )}
              {accountsLoading && !accounts.switchFailed && (
                <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                  {accounts.failed ? t("picker.accountFailed") : "…"}
                </div>
              )}
              {signedOut && authAppliesToOwner && !ownerAuthNote && auth?.onRefresh && (
                <DrivenRow tabbable kind="button" className="acpmux-cols-row" onPick={() => auth.onRefresh?.()}>
                  <span className="acpmux-cols-name">{t("harnesses.checkAgain")}</span>
                </DrivenRow>
              )}
            </div>
          )}
        </div>
      )}
      {!emptyAccountsSwap && showAddRow && (
        <>
          <hr className="acpmux-cols-sep" />
          <div className="acpmux-cols-subfoot">
            <DrivenRow tabbable kind="button" className="acpmux-cols-add" onPick={() => openAdd("accounts")}>
              <span className="acpmux-cols-profile-lead">
                <span className="acpmux-cols-profile-icon" aria-hidden="true">
                  <PlusIcon size={14} />
                </span>
                <span className="acpmux-cols-name acpmux-cols-add-label">{addRowLabel}</span>
              </span>
              <span className="acpmux-cols-add-hint">{addMethodsHint}</span>
            </DrivenRow>
          </div>
        </>
      )}
    </div>
  );

  const addPanel =
    accountView === "add" && addAccount && addFamily ? (
      <AddAccountPanel
        key={addFamily}
        variant="inline"
        add={addAccount}
        family={addFamily}
        harnessName={harnessName}
        backLabel={addReturnTo === "models" ? "Models" : "Accounts"}
        {...(accountSignIn ? { signIn: accountSignIn } : {})}
        {...(accountLogIn ? { logIn: () => accountLogIn(addFamily) } : {})}
        {...((account?.accounts.addSubscriptionOnly ?? appAccounts?.addSubscriptionOnly)
          ? { kinds: ["direct-subscription"] as const, allowToken: false }
          : {})}
        existing={accounts.list?.ids ?? []}
        onPendingChange={setAddPending}
        onClose={closeAdd}
        onAdded={async (newRouteId) => {
          setAddPending(false);
          if (newRouteId && (notConnected || !accounts.list?.active)) {
            if (showAccountsForOwner && account) {
              await accounts.pick(newRouteId);
            } else {
              const setDefault = account?.accounts.setDefault ?? appAccounts?.setDefault;
              await setDefault?.(addFamily, newRouteId).catch(() => undefined);
            }
          }
          accounts.reload();
          if (signInCtx?.recheckAuth) {
            signInCtx.recheckAuth();
          } else {
            signInCtx?.recheckSession?.();
            signInCtx?.recheckHealth?.();
          }
          setAccountView("accounts");
        }}
      />
    ) : null;

  const unsigned = !query && !locked && !!shown && !shown.starred && notConnected;
  const modelRow = (model: QuickModel, index: number) => {
    const stars = families.stars;
    const starred = stars?.has(model) ?? false;
    const running = isChosen(model);
    return (
      <DrivenRow
        key={`${model.family}\u0000${model.id}`}
        data-flip={`${model.family}\u0000${model.id}`}
        id={`acpmux-cols-model-${index}`}
        kind="option"
        // Only the rows near the view are drawn (ModelRowWindow): each names its place in the whole list.
        aria-setsize={rows.length}
        aria-posinset={index + 1}
        aria-selected={running}
        aria-disabled={model.disabled ? true : undefined}
        className="acpmux-cols-row"
        // A row with a note beside its name (the plan's included models): the name keeps one line and the note
        // takes what is left, cut with an ellipsis (quickModelColumns.css).
        data-tagged={model.tag ? "" : undefined}
        data-hl={index === hl ? "" : undefined}
        // The provider the row lands, for assistive tech: the tooltip names the model alone (Lucas 2026-11-11).
        aria-description={model.hint ?? model.provider}
        onPick={() => {
          setCol(1);
          pickModel(index);
        }}
      >
        {/* The name's tooltip is the name alone, only while the row cuts it off (titleTooltips repeatsLabel), at
            once (Lucas 2026-11-11: no provider or model id, and no wait). */}
        {twins.has(model) ? (
          <span className="acpmux-cols-text">
            {/* tooltip-allow: a cut model name in full. */}
            <span className="acpmux-cols-name" {...tooltipProps(model.name, undefined)} data-tooltip-instant="">
              {model.name}
            </span>
            <span className="acpmux-cols-id">{model.id}</span>
          </span>
        ) : (
          // tooltip-allow: a cut model name in full.
          <span className="acpmux-cols-name" {...tooltipProps(model.name, undefined)} data-tooltip-instant="">
            {model.name}
          </span>
        )}
        {model.tag && (
          // tooltip-allow: a short or cut note in full.
          <span
            className="acpmux-cols-tag"
            {...tooltipProps(model.tagTitle ?? model.tag, undefined)}
            data-tooltip-instant=""
          >
            {model.tag}
          </span>
        )}
        {stars && (
          <Button
            bare
            type="button"
            className="acpmux-cols-star"
            tabIndex={-1}
            data-on={starred ? "" : undefined}
            aria-pressed={starred}
            aria-label={`${t(starred ? "picker.unstar" : "picker.star")}: ${model.name}`}
            {...tooltipProps(t(starred ? "picker.unstar" : "picker.star"), undefined)}
            onPointerDown={(event) => event.preventDefault()}
            onClick={(event) => {
              event.stopPropagation();
              stars.toggle(model);
            }}
          >
            <StarIcon filled={starred} />
          </Button>
        )}
        {/* The running model's mark, while another is held, takes the check's slot: the same box and place as
            the check it replaces, so picking another model moves nothing. */}
        <span className="acpmux-cols-check">
          {running ? <CheckIcon /> : used && isRunning(model) ? <UsedMark look={used} /> : null}
        </span>
      </DrivenRow>
    );
  };

  // The column's items: a search's family headings, each before its matches; else one plain list, no
  // caption for the tab or its Legacy models, which follow its models (standup 2026-11-12: "we don't need
  // labels"; the rail's selected tab names the harness). Only those near the view draw (ModelRowWindow).
  type Entry = { group: NonNullable<typeof groups>[number] } | { model: QuickModel; index: number };
  const entries: Entry[] = [];
  if (groups) {
    let index = 0;
    for (let g = 0; g < groups.length; g += 1) {
      const group = groups[g]!;
      entries.push({ group });
      const groupRows = group.rows;
      for (let i = 0; i < groupRows.length; i += 1) {
        entries.push({ model: groupRows[i]!, index });
        index += 1;
      }
    }
  } else {
    for (let index = 0; index < rows.length; index += 1) {
      entries.push({ model: rows[index]!, index });
    }
  }
  const items = entries.map((entry) =>
    "group" in entry ? { key: `group\u0000${entry.group.id}`, group: true } : { key: keyOf(entry.model) },
  );
  const focusItem = hl < 0 ? -1 : entries.findIndex((entry) => "index" in entry && entry.index === hl);
  const renderEntry = (at: number) => {
    const entry = entries[at]!;
    if (!("group" in entry)) return modelRow(entry.model, entry.index);
    const { group } = entry;
    return (
      <div key={`group\u0000${group.id}`} className="acpmux-cols-group" data-flip={`group\u0000${group.id}`}>
        <AgentMark agent={list.find((family) => family.id === group.rows[0]?.family)?.mark} size={12} />
        {group.name}
        {group.note && <span className="acpmux-cols-group-note">{group.note}</span>}
      </div>
    );
  };

  const pickTune = (index: number, disabled: boolean, action: () => void) => {
    if (disabled) return;
    setCol(2);
    setTuneKeys(false);
    setTuneHl(index);
    // A level, provider or Fast lands at once; the menu stays open (#50998).
    action();
  };

  const tabEmpty = !query && !!shown && !shown.cloudSoon && rows.length === 0;
  const shownNote = shownNeedsLogIn ? t("harnesses.signedOut") : shown?.note;
  const shownId = shown?.id;
  const ownerId = owner?.id;
  const shownAuthLogin = auth?.onLogin;
  const shownCanAuthLogin =
    shownId === ownerId && authAppliesToOwner && Boolean(shownAuthLogin) && canSessionLogin(auth!.verdict);
  const shownCtxLogIn = signInCtx?.logIn;
  const shownLogIn = shownNeedsLogIn
    ? shownCanAuthLogin
      ? () => shownAuthLogin?.()
      : shownLogInCommand && shownCtxLogIn
        ? () => shownCtxLogIn(shown!.id, shownLogInCommand)
        : undefined
    : shown?.logIn;
  const shownLogInLabel = shownNeedsLogIn ? undefined : shown?.logInLabel;
  const shownLogInKeepsOpen = shownNeedsLogIn ? false : !!shown?.logInKeepsOpen;
  const onUpdateArrowUp = (event: React.KeyboardEvent<HTMLButtonElement>) => {
    if (
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey ||
      event.key !== "ArrowUp"
    )
      return;
    event.preventDefault();
    field.current?.focus();
  };
  return (
    <>
      <Button
        bare
        ref={(node) => {
          const el = node as HTMLButtonElement | null;
          buttonRef.current = el;
          triggerRef.current = el;
          anchorState.setElements(el, el);
        }}
        type="button"
        className="ui-button acpmux-picker-button"
        data-menu={chip["data-menu"]}
        data-popup-open={open ? "" : undefined}
        aria-label={chip.label}
        {...(chip.title !== undefined
          ? tooltipProps(chip.title, chip["data-tooltip-shortcut"])
          : { "data-tooltip-shortcut": chip["data-tooltip-shortcut"] })}
        {...press}
        // A mouse press never focuses the chip, as in the list menu: a press that closes the menu and lands a pick leaves the keyboard in the prompt.
        onPointerDown={(event) => {
          press.onPointerDown(event);
          if (isMousePress(event)) event.preventDefault();
        }}
        // The closed chip opens on ArrowDown too, as the list menu did.
        onKeyDown={(event) => {
          if (
            event.defaultPrevented ||
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            event.metaKey ||
            event.ctrlKey ||
            event.altKey ||
            event.shiftKey ||
            event.key !== "ArrowDown" ||
            open
          )
            return;
          event.preventDefault();
          onOpenChange(true);
        }}
      >
        {children}
      </Button>
      <Popover
        id={press["aria-controls"]}
        open={open}
        onOpenChange={(next, details) => {
          if (!next && accountView === "add" && addPending) return;
          // Escape steps back from add -> accounts -> models, then clears a search, then closes the menu.
          if (!next && details?.escape) {
            if (accountView === "add") {
              closeAdd();
              return;
            }
            if (accountView === "accounts") {
              returnToModels();
              return;
            }
            if (query) {
              setQuery("");
              setModelHl(-1);
              setCol(1);
              setTuneHl(0);
              return;
            }
          }
          finish(next, !!details?.escape);
        }}
        anchor={open ? anchor : null}
        label={t("picker.model")}
        className="acpmux-cols"
        side={side}
        align={align}
        flip={false}
        // Its own size rule (widthOf, heightOf, sizeHold): the shared floor (ui/popupSettle.ts) keeps the widest width, so a drag could never narrow it and its pin moved the menu off its chip.
        popupSettle="own"
        initialFocus={field}
        finalFocus={false}
      >
        {!accountsOpen && (
          <>
            {/* The outer edge, away from the chip it lines up with: a drag sets the menu's width for every
                composer, a double-click goes back to the default (modelMenuWidth.ts). */}
            {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; the width also has its default */}
            <div
              className="acpmux-cols-resize"
              {...RESIZE_HANDLE_PROPS}
              data-edge={align === "end" ? "start" : "end"}
              aria-hidden="true"
              onPointerDown={(event) => startResize(event, "width")}
              onDoubleClick={() => setModelMenuWidth(undefined)}
            />
            {/* The edge away from the chip, top or bottom: a drag sets the menu's height for every composer,
                a double-click goes back to the default (modelMenuWidth.ts). */}
            {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; the height also has its default */}
            <div
              className="acpmux-cols-resize-y"
              {...RESIZE_HANDLE_PROPS}
              data-edge={side === "top" ? "top" : "bottom"}
              aria-hidden="true"
              onPointerDown={(event) => startResize(event, "height")}
              onDoubleClick={() => setModelMenuHeight(undefined)}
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
                setModelMenuWidth(undefined);
                setModelMenuHeight(undefined);
              }}
            />
          </>
        )}
        {/* ui-allow: Up, Down, Left, Right and Return move through the columns, as in a column browser. */}
        {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- the field's keys bubble here: arrows move the columns */}
        <div
          ref={frameRef}
          className="acpmux-cols-frame"
          data-panel={accountView === "closed" ? "models" : accountView}
          style={
            natural?.effort ? ({ "--acpmux-cols-tune-fit": `${natural.effort}px` } as React.CSSProperties) : undefined
          }
          onKeyDown={keyDown}
          // In models view, keep keyboard focus on the search field when clicking rows or gaps (except scrollbars).
          // In inline accounts/add views, let buttons and inputs take focus normally.
          onPointerDown={(event) => {
            if (accountsOpen) return;
            const target = event.target as Element;
            if (
              target !== field.current &&
              !target.classList?.contains("acpmux-cols-list") &&
              !target.classList?.contains("acpmux-cols-tune-scroll")
            )
              event.preventDefault();
          }}
        >
          {addPanel ? (
            addPanel
          ) : accountView === "accounts" && avatarShown ? (
            accountsPanel
          ) : (
            <>
              {/* The search row, its strips and the rail and models sit on the left; the effort column
              runs the whole height on the right, up to the search row (standup 2026-11-12, as T3 Code
              does it), so its Effort caption sits level with the search field. */}
              <div
                ref={bodyRef}
                className="acpmux-cols-body"
                style={
                  natural?.effort
                    ? ({ "--acpmux-cols-tune-fit": `${natural.effort}px` } as React.CSSProperties)
                    : undefined
                }
                data-tune-fit={natural?.effort}
              >
                <div className="acpmux-cols-search">
                  <span className="acpmux-cols-corner">
                    {tabs[0]?.starred && (
                      <DrivenRow
                        key={tabs[0].key}
                        kind="tab"
                        aria-selected={!query && tabs[0] === shownTab}
                        aria-label={tabs[0].name}
                        title={tabs[0].name}
                        data-tooltip-side="left"
                        className="acpmux-cols-tab"
                        data-hl={!query && tabs[0] === shownTab ? "" : undefined}
                        data-tab-key={tabs[0].key}
                        onPick={() => {
                          setCol(1);
                          showTab(0);
                        }}
                      >
                        <StarIcon filled={!query && tabs[0] === shownTab} />
                      </DrivenRow>
                    )}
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
                    onScroll={(event) => scheduleMarkFades(event.currentTarget)}
                    data-col-focus={col === 0 && railKeys ? "" : undefined}
                  >
                    {tabs.map((entry, index) => {
                      if (index === 0 && entry.starred) return null;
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
                            family.setUp ||
                            family.notInstalled ||
                            family.unavailable ||
                            (family.note && family.logInLabel)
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
                  {shownSetup && (
                    <div className="acpmux-cols-setup-wrap">
                      <output className="acpmux-cols-setup" data-busy={shownSetup.busy ? "" : undefined}>
                        {shownSetup.busy && <WaitSpinner size={12} className="acpmux-cols-setup-spinner" loading />}
                        <span className="acpmux-cols-setup-text">
                          <span>{shownSetup.text}</span>
                          {shownSetup.detail && (
                            // tooltip-allow: the installer's last line can run long; the strip shows one line
                            <span className="acpmux-cols-setup-detail" {...tooltipProps(shownSetup.detail, undefined)}>
                              {shownSetup.detail}
                            </span>
                          )}
                        </span>
                        {shownSetup.actions.map((action) => (
                          <Button
                            bare
                            key={action.label}
                            type="button"
                            className="acpmux-cols-update-action"
                            onClick={action.run}
                          >
                            {action.label}
                          </Button>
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
                    onScroll={(event) => scheduleMarkFades(event.currentTarget)}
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
                          if (!shown.logInKeepsOpen) close();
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
                            : shownAwaitsSignIn
                              ? t("picker.signInToUse", { harness: shownTab?.name ?? shown.name })
                              : (shownNote ?? (shown.starred ? t("picker.starredNone") : t("picker.noModelsYet")))}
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
                    {!query && !locked && !!shown && !shown.cloudSoon && shownNote && shownLogIn && (
                      <DrivenRow
                        kind="button"
                        className="acpmux-cols-row"
                        onPick={() => {
                          if (inPlaceAdd && shown.id === owner?.id) {
                            openAdd("models");
                            return;
                          }
                          if (!shownLogInKeepsOpen) close();
                          shownLogIn();
                        }}
                      >
                        <span className="acpmux-cols-name">{shownLogInLabel ?? t("harness.logIn")}</span>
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
                        aria-disabled={shown.setup?.busy || undefined}
                        onPick={() => {
                          // An install runs in place, in the background: the menu stays open on its
                          // progress, and the person may pick any other harness's model meanwhile.
                          if (shown.setUpInPlace) {
                            if (!shown.setup?.busy) shown.setUp?.();
                            return;
                          }
                          close();
                          shown.setUp?.();
                        }}
                      >
                        <span className="acpmux-cols-name">{shown.setUpLabel ?? t("harnesses.install")}</span>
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
                    onScroll={(event) => scheduleMarkFades(event.currentTarget)}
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
                        {ladder.map((choice, index) => {
                          const disabled = focusOff || !canLandEffort;
                          return (
                            <TuneRow
                              key={choice.id}
                              checked={levelChosen && choice.id === level}
                              disabled={disabled}
                              highlighted={col === 2 && index === tuneHl}
                              lit={!!named?.effort && choice.id === named.effort}
                              onPick={() => pickTune(index, disabled, () => pickLevel(choice.id))}
                            >
                              <span className="acpmux-cols-name">{choice.name}</span>
                              <span className="acpmux-cols-check">
                                {levelChosen && choice.id === level && <CheckIcon />}
                              </span>
                            </TuneRow>
                          );
                        })}
                        {offers.length > 0 && <div className="acpmux-cols-caption">{t("picker.provider")}</div>}
                        {offers.map((offer, index) => {
                          const disabled = focusOff || !!offer.disabled;
                          const rowIndex = ladder.length + index;
                          return (
                            <TuneRow
                              key={offer.id}
                              checked={offer === runningOffer}
                              disabled={disabled}
                              highlighted={col === 2 && rowIndex === tuneHl}
                              title={`${offer.provider} · ${offer.id}`}
                              onPick={() => pickTune(rowIndex, disabled, () => pickOffer(offer))}
                            >
                              <span className="acpmux-cols-name acpmux-cols-provider">{offer.provider}</span>
                              <span className="acpmux-cols-check">
                                {offer === runningOffer ? (
                                  <CheckIcon />
                                ) : used && offer.id === current && focus.family === families.current ? (
                                  <UsedMark look={used} />
                                ) : null}
                              </span>
                            </TuneRow>
                          );
                        })}
                      </>
                    )}
                  </div>
                  {focus && fastShown && (
                    <div className="acpmux-cols-tune-foot">
                      <TuneRow
                        key="fast"
                        kind="switch"
                        checked={fastOn}
                        disabled={focusOff}
                        highlighted={col === 2 && ladder.length + offers.length === tuneHl}
                        lit={!!named?.fast}
                        onPick={() => pickTune(ladder.length + offers.length, focusOff, toggleFast)}
                      >
                        <span className="acpmux-cols-name">{t("picker.chipFast")}</span>
                        <span className="acpmux-cols-switch" data-on={fastOn ? "" : undefined} aria-hidden="true" />
                      </TuneRow>
                    </div>
                  )}
                </div>
              </div>
              {!ownModel && (
                <>
                  <hr className="acpmux-cols-sep" />
                  <div
                    className="acpmux-cols-profile-foot"
                    data-split={showDirectFooterAdd ? "" : undefined}
                    data-unsigned={unsigned ? "" : undefined}
                  >
                    {avatarShown && hasFooterLogIn ? (
                      <Button
                        bare
                        type="button"
                        className="acpmux-cols-profile-bar"
                        data-log-in=""
                        aria-label={t("picker.signInTo", { harness: ownerName })}
                        {...tooltipProps(t("picker.signInTo", { harness: ownerName }), undefined)}
                        onPointerDown={(event) => event.preventDefault()}
                        onClick={onFooterLogIn}
                      >
                        <span className="acpmux-cols-profile-lead">
                          <span className="acpmux-cols-profile-icon" aria-hidden="true">
                            <UserIcon size={14} />
                          </span>
                          <span className="acpmux-cols-profile-name">{t("harness.logIn")}</span>
                        </span>
                      </Button>
                    ) : avatarShown ? (
                      showDirectFooterAdd ? (
                        <>
                          <div className="acpmux-cols-profile-foot-main">
                            <Button
                              bare
                              type="button"
                              className="acpmux-cols-profile-bar"
                              aria-label={`${ownerName} ${t("picker.account")}: ${faceName}`}
                              {...tooltipProps(showFooterHarness ? `${ownerName} ${faceName}` : faceName, undefined)}
                              onPointerDown={(event) => event.preventDefault()}
                              onClick={openAccountsFromFooter}
                            >
                              <span className="acpmux-cols-profile-lead">
                                <span className="acpmux-cols-profile-icon" aria-hidden="true">
                                  {face?.glyph === "key" ? <KeyIcon size={14} /> : <UserIcon size={14} />}
                                </span>
                                {showFooterHarness && <span className="acpmux-cols-profile-harness">{ownerName}</span>}
                                <span className="acpmux-cols-profile-name">{faceName}</span>
                                <ChevronRightIcon />
                              </span>
                            </Button>
                          </div>
                          <div className="acpmux-cols-profile-foot-add">
                            <span className="acpmux-cols-profile-divider" aria-hidden="true" />
                            <Button
                              bare
                              type="button"
                              className="acpmux-cols-profile-add"
                              onPointerDown={(event) => event.preventDefault()}
                              onClick={() => openAdd("models")}
                            >
                              <PlusIcon size={12} />
                              <span>{t("picker.addAccount")}</span>
                            </Button>
                          </div>
                        </>
                      ) : (
                        <Button
                          bare
                          type="button"
                          className="acpmux-cols-profile-bar"
                          aria-label={`${ownerName} ${t("picker.account")}: ${faceName}`}
                          {...tooltipProps(`${ownerName} ${faceName}`, undefined)}
                          onPointerDown={(event) => event.preventDefault()}
                          onClick={openAccountsFromFooter}
                        >
                          <span className="acpmux-cols-profile-lead">
                            <span className="acpmux-cols-profile-icon" aria-hidden="true">
                              {face?.glyph === "key" ? <KeyIcon size={14} /> : <UserIcon size={14} />}
                            </span>
                            {showFooterHarness && <span className="acpmux-cols-profile-harness">{ownerName}</span>}
                            <span className="acpmux-cols-profile-name">{faceName}</span>
                          </span>
                          <span className="acpmux-cols-profile-right">
                            {visibleAccountCount > 1 && (
                              <span className="acpmux-cols-profile-count">{visibleAccountCount} accounts</span>
                            )}
                            <ChevronRightIcon />
                          </span>
                        </Button>
                      )
                    ) : (
                      <span className="acpmux-cols-profile-bar" data-placeholder="">
                        <span className="acpmux-cols-profile-lead">
                          <span className="acpmux-cols-profile-icon" data-empty="" aria-hidden="true">
                            <UserIcon size={14} />
                          </span>
                          <span className="acpmux-cols-profile-name">
                            {/* A harness this Mac lacks has no sign-in to speak of yet. */}
                            {owner
                              ? owner.notInstalled
                                ? t("harnesses.notInstalled")
                                : t("picker.notSignedIn")
                              : t("picker.account")}
                          </span>
                        </span>
                      </span>
                    )}
                  </div>
                </>
              )}
              {menu.updates ? (
                <HarnessUpdatesSection
                  updates={menu.updates}
                  onOwnUpdate={close}
                  firstAction={updateAction}
                  onFirstKeyDown={onUpdateArrowUp}
                />
              ) : (
                menu.update && (
                  <>
                    <hr className="acpmux-cols-sep" />
                    <div className="acpmux-cols-update">
                      <span>{menu.update.text}</span>
                      {menu.update.skip && <HarnessUpdateDismissButton onDismiss={menu.update.skip} />}
                      <Button
                        bare
                        ref={updateAction}
                        type="button"
                        className="acpmux-cols-update-action"
                        onKeyDown={onUpdateArrowUp}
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
            </>
          )}
        </div>
      </Popover>
    </>
  );
}
