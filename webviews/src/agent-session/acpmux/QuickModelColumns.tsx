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
import { HarnessUpdatesSection } from "./HarnessUpdates";
import React, { useCallback, useContext, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { WaitSpinner } from "./conversation/WaitSpinner";
import { AgentMark } from "../shared/AgentMark";
import { Popover, type UiVirtualAnchor } from "../../ui/Popover";
import { ListWindow } from "./ListWindow";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { focusRoute } from "../../ui/focusRoute";
import { DrivenList, DrivenRow } from "../../ui/DrivenList";
import { asPlainKey, useListKeys } from "../../ui/useListKeys";
import type { ListCommand } from "../../ui/keyStyle";
import { isMousePress } from "../../ui/pressRelease";
import { useOpenSide } from "../../ui/openSide";
import { AddAccountDialog } from "./AddAccountDialog";
import { SearchIcon } from "./ComposerPickers";
import { nearestLevel, reasoningChoices, type Choice } from "./composerPickerModel";
import { isDefaultChoice, modelIdName } from "./defaultChoice";
import { useT } from "./i18n";
import { OnNewTab } from "./newTabComposer";
import { isModelRouterKind } from "./routerKinds";
import { agentKey } from "../shared/agentKey";
import { agentDisplayName } from "./agents";
import { authLoginText, authText, canSessionLogin } from "./sessionAuth";
import { signInName, useChatAccounts, type ChatAccount } from "./chatAccounts";
import { QuickModelMenu, StarIcon, UsedMark } from "./QuickModelMenu";
import { ClaudeConnectRow } from "./ClaudeConnectRow";
import { droppedOrder, orderTabs, setModelPickerOrder, useModelPickerOrder } from "./modelPickerOrder";
import { startRailDrag } from "./railReorder";
import { CHAT_COLUMN } from "./modelPickerLayout";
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
  MODEL_LIST_ESTIMATES,
  familyTabs,
  heldTab,
  initialOf,
  leadRoute,
  menuSizeNames,
  namesKeyOf,
  otherTabRoutes,
  plainModelList,
  runsOffers,
  searchModelList,
  searchSectionGroups,
  sectionsOfRows,
  symbolOf,
  useAccountList,
  type ModelList,
  type QuickFamily,
  type QuickMenu,
  type QuickModel,
  type QuickSearchSection,
  type UsedLook,
} from "./quickModelMenuModel";
import { RESIZE_HANDLE_PROPS } from "../../scrollers";
import { useStableCallback } from "./stableCallback";
import "./quickModelColumns.css";

type Column = 0 | 1 | 2;

/// A settings-column row: an effort level, a provider of a model several serve, or Fast mode.
type TuneRow =
  | { kind: "level"; choice: Choice }
  | { kind: "offer"; offer: QuickModel & { provider: string } }
  | { kind: "fast" };

const HUES = [250, 160, 30, 300, 200, 90];

/// The Starred tab's id when the picker sends none (nothing starred yet).
const STARRED_TAB = "\u0000starred";

/// A search's list, kept by its sections (the same array for a query read before): a deleted letter
/// lists the groups and rows it made before.
const searchListKept = new WeakMap<
  readonly QuickSearchSection[],
  { rail: readonly QuickFamily[]; running: string | undefined; list: ModelList }
>();
function keptSearchList(
  sections: readonly QuickSearchSection[],
  rail: readonly QuickFamily[],
  running: string | undefined,
) {
  const kept = searchListKept.get(sections);
  if (kept && kept.rail === rail && kept.running === running) return kept.list;
  const list = searchModelList(searchSectionGroups(sections, rail, running));
  searchListKept.set(sections, { rail, running, list });
  return list;
}

/// What the avatar draws: an account's initial on its own fill, a key for an API key, or a person for
/// the harness's own login.
type Face = { id: string; name: string; glyph?: "key" | "person" };

function faceOf(account: ChatAccount | undefined, fallback: string): Face {
  if (!account) return { id: fallback, name: fallback, glyph: "person" };
  return { id: account.id, name: account.name, ...(account.kind === "direct-api-key" ? { glyph: "key" } : {}) };
}

function Avatar({ face, size, badge }: { face?: Face; size: number; badge?: string }) {
  let sum = 0;
  for (let i = 0; i < (face?.id.length ?? 0); i++) sum += face!.id.charCodeAt(i);
  const hue = HUES[sum % HUES.length]!;
  const b = Math.round(size * 0.5);
  return (
    <span className="acpmux-cols-avatar-wrap" style={{ width: size, height: size }}>
      <span
        className="acpmux-cols-avatar"
        data-empty={face ? undefined : ""}
        aria-hidden="true"
        style={{
          width: size,
          height: size,
          fontSize: Math.round(size * 0.45),
          ...(face ? { background: `oklch(0.62 0.09 ${hue})` } : {}),
        }}
      >
        {!face || face.glyph === "person" ? (
          <svg width={size * 0.56} height={size * 0.56} viewBox="0 0 12 12">
            <circle cx="6" cy="4.2" r="2.1" fill="none" stroke="currentColor" strokeWidth="1.1" />
            <path
              d="M2.2 10.6c.6-2 2-3 3.8-3s3.2 1 3.8 3"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.1"
              strokeLinecap="round"
            />
          </svg>
        ) : face.glyph === "key" ? (
          <svg width={size * 0.5} height={size * 0.5} viewBox="0 0 12 12">
            <circle cx="4" cy="6" r="2.4" fill="none" stroke="currentColor" strokeWidth="1.4" />
            <path d="M6.3 6H11M9.4 6v1.8" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
          </svg>
        ) : (
          initialOf(face.name)
        )}
      </span>
      {badge && (
        <span className="acpmux-cols-avatar-badge" style={{ width: b, height: b }}>
          <AgentMark agent={badge} size={Math.round(b * 0.72)} />
        </span>
      )}
    </span>
  );
}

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

/// How far a row's glide moves it now (its keyframe's transform), in px; 0 when it does not glide.
function glideOffset(row: HTMLElement): number {
  const transform = row.ownerDocument.defaultView?.getComputedStyle(row).transform ?? "none";
  const match = /^matrix\(([^)]+)\)$/.exec(transform);
  const dy = match ? Number(match[1]!.split(",")[5]) : 0;
  return Number.isFinite(dy) ? dy : 0;
}

/// Keeps a column's highlighted row in view as the keyboard moves it. Reads the row's own slot, not
/// where a glide draws it this frame: a row gliding up from far below scrolled the list down to its old
/// place and it stayed there (Lucas 2026-11-25, a search for "pi").
function useRowInView(list: React.RefObject<HTMLDivElement | null>, key: unknown) {
  useLayoutEffect(() => highlightInView(list.current), [list, key]);
}

/// Scrolls `scroller` the least that shows its highlighted row's own slot.
function highlightInView(scroller: HTMLElement | null) {
  const row = scroller?.querySelector<HTMLElement>("[data-hl]");
  if (!scroller || !row) return;
  if (!row.hasAttribute("data-flipping")) {
    row.scrollIntoView?.({ block: "nearest" });
    return;
  }
  const view = scroller.getBoundingClientRect();
  const box = row.getBoundingClientRect();
  const top = box.top - glideOffset(row) - view.top;
  const bottom = top + box.height;
  if (top < 0) scroller.scrollTop += top;
  else if (bottom > scroller.clientHeight) scroller.scrollTop += bottom - scroller.clientHeight;
}

type QuickSurfaceProps = React.ComponentProps<typeof QuickModelMenu>;

/// The model button's menu: columns where it has a rail, else the list menu. A chat on the Chief (which
/// picks its own model) keeps the columns, its tab saying so (Lucas 2026-11-25: a click on Chief "takes
/// you back to the other design").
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

/// A models-column row. Its props are its own data and handlers with one identity (useStableCallback), so a
/// key that lists the same model at the same place, or moves the highlight elsewhere, draws it no more
/// (cmux#74194: each key drew every drawn row again, ~25, with the star and the mark).
const ModelRow = React.memo(function ModelRow({
  model,
  index,
  highlighted,
  chosen,
  twin,
  usedLook,
  starred,
  onPickRow,
  onStar,
}: {
  model: QuickModel;
  /** Its place among the rows (not the entries). */
  index: number;
  highlighted: boolean;
  /** It has the check: the pick made here, the held model or the running one. */
  chosen: boolean;
  /** Another row of its group reads the same: it shows its model id too (`twinRows`). */
  twin: boolean;
  /** The "used here" mark of the model a started chat ran. */
  usedLook: UsedLook | undefined;
  /** Whether it is starred; undefined where models take no star. */
  starred: boolean | undefined;
  onPickRow(index: number): void;
  onStar(model: QuickModel): void;
}) {
  const t = useT();
  return (
    <DrivenRow
      data-flip={`${model.family}\u0000${model.id}`}
      id={`acpmux-cols-model-${index}`}
      kind="option"
      aria-selected={chosen}
      aria-disabled={model.disabled ? true : undefined}
      className="acpmux-cols-row"
      data-hl={highlighted ? "" : undefined}
      // The provider the row lands, for assistive tech: the tooltip names the model alone (Lucas 2026-11-11).
      aria-description={model.hint ?? model.provider}
      onPick={() => onPickRow(index)}
    >
      {/* The name's tooltip is the name alone, only while the row cuts it off (titleTooltips repeatsLabel), at
          once (Lucas 2026-11-11: no provider or model id, and no wait). */}
      {twin ? (
        <span className="acpmux-cols-text">
          {/* tooltip-allow: a cut model name in full. */}
          <span className="acpmux-cols-name" title={model.name} data-tooltip-instant="">
            {model.name}
          </span>
          <span className="acpmux-cols-id">{model.id}</span>
        </span>
      ) : (
        // tooltip-allow: a cut model name in full.
        <span className="acpmux-cols-name" title={model.name} data-tooltip-instant="">
          {model.name}
        </span>
      )}
      {model.tag && <span className="acpmux-cols-tag">{model.tag}</span>}
      {starred !== undefined && (
        <button
          type="button"
          className="acpmux-cols-star"
          tabIndex={-1}
          data-on={starred ? "" : undefined}
          aria-pressed={starred}
          aria-label={`${t(starred ? "picker.unstar" : "picker.star")}: ${model.name}`}
          title={t(starred ? "picker.unstar" : "picker.star")}
          onPointerDown={(event) => event.preventDefault()}
          onClick={(event) => {
            event.stopPropagation();
            onStar(model);
          }}
        >
          <StarIcon filled={starred} />
        </button>
      )}
      {/* The running model's mark, while another is held, takes the check's slot: the same box and place as
          the check it replaces, so picking another model moves nothing. */}
      <span className="acpmux-cols-check">
        {chosen ? <CheckIcon /> : usedLook ? <UsedMark look={usedLook} /> : null}
      </span>
    </DrivenRow>
  );
});

/// A search's harness heading in the models column: drawn again only when its harness or note changes.
const GroupHeading = React.memo(function GroupHeading({
  id,
  name,
  note,
  mark,
}: {
  id: string;
  name: string;
  note: string | undefined;
  mark: React.ComponentProps<typeof AgentMark>["agent"];
}) {
  return (
    <div className="acpmux-cols-group" data-flip={`group\u0000${id}`}>
      <AgentMark agent={mark} size={12} />
      {name}
      {note && <span className="acpmux-cols-group-note">{note}</span>}
    </div>
  );
});

/// A settings-column row (a level, a provider, Fast): a pick moves the keyboard to it (`onFocusRow`), then
/// lands it (`onLand`). A component, not a function the menu calls in render: the menu passes it handlers
/// that reach its refs, and the compiler cannot compile a render that calls a function with them.
function SettingsRow({
  index,
  highlighted,
  checked,
  disabled,
  kind = "radio",
  title,
  lit = false,
  onFocusRow,
  onLand,
  children,
}: {
  index: number;
  highlighted: boolean;
  checked: boolean;
  disabled: boolean;
  kind?: "radio" | "switch";
  title?: string;
  /** The level or Fast a search named: Enter lands it (`named`). */
  lit?: boolean;
  onFocusRow(index: number): void;
  onLand(): void;
  children: React.ReactNode;
}) {
  return (
    <DrivenRow
      kind={kind}
      aria-checked={checked}
      aria-disabled={disabled ? true : undefined}
      className="acpmux-cols-row"
      data-hl={highlighted ? "" : undefined}
      data-named={lit ? "" : undefined}
      title={title}
      onPick={() => {
        if (disabled) return;
        onFocusRow(index);
        // A level, provider or Fast lands at once; the menu stays open (#50998).
        onLand();
      }}
    >
      {children}
    </DrivenRow>
  );
}

/// The menu's anchor: `chip` as placed now, read each time the popup is placed, its box pinned while
/// the window keeps its size, from one opening to its close (a pick renames the chip, and a changed name
/// never moves the menu under the pointer). Made outside the component: the React Compiler cannot
/// compile an object with a getter, and skipped the whole menu for one, so each key rendered every row
/// and column again.
function chipAnchor(chip: HTMLElement | null): UiVirtualAnchor {
  let pinned: { rect: DOMRect; width: number; height: number } | undefined;
  return {
    getBoundingClientRect: () => {
      const view = chip?.ownerDocument.defaultView;
      const size = { width: view?.innerWidth ?? 0, height: view?.innerHeight ?? 0 };
      if (pinned && pinned.width === size.width && pinned.height === size.height) return pinned.rect;
      const rect = chip?.getBoundingClientRect() ?? new DOMRect();
      pinned = rect.width > 0 ? { rect, ...size } : undefined;
      return rect;
    },
    contextElement: chip ?? undefined,
  };
}

/// The rows the menu's default height has room for (fitMenuHeight): six levels and Fast.
const DEFAULT_TUNE_SHAPE: TuneShape = { rows: 6, captions: 0, fast: true };

function Columns({
  open,
  onOpenChange,
  // Named as a ref: the compiler then knows the button may write it (a prop it cannot tell is a ref,
  // written, skipped the whole menu).
  trigger: triggerRef,
  chip,
  menu,
  children,
}: QuickSurfaceProps & { menu: QuickMenu & { families: NonNullable<QuickMenu["families"]> } }) {
  const t = useT();
  const newTab = useContext(OnNewTab);
  // The menu's button is read each time the popup is placed: a composer can remount its controls row as
  // the menu opens, and an element read once has no box (the menu went to New Tab's top left).
  const button = useRef<HTMLButtonElement | null>(null);
  // The menu's button as state too: the anchor is the button drawn now, and a remounted one (a
  // composer's controls row as the menu opens) is a new anchor. A new opening pins its box again.
  const [buttonElement, setButtonElement] = useState<HTMLButtonElement | null>(null);
  const holdButton = useCallback(
    (node: HTMLButtonElement | null) => {
      button.current = node;
      triggerRef.current = node;
      setButtonElement(node);
    },
    [triggerRef],
  );
  const { open: sideOpen, setOpen: setSideOpen, side } = useOpenSide(triggerRef, newTab ? "bottom" : "top", 280);
  if (sideOpen !== open) setSideOpen(open);
  // On close the keyboard goes: after a pick, to the picker (which focuses the prompt); otherwise to the
  // chip once the popup has gone (after a pointerup's focus), unless the press focused something else.
  // Each open counts one: a menu reopened before the chip takes focus (⌘⌃M right after Escape) keeps it
  // in its search field.
  const opens = useRef(0);
  useLayoutEffect(() => {
    if (open) opens.current += 1;
  }, [open]);
  const returnToChip = () => {
    const chip = button.current ?? triggerRef.current;
    const closedAt = opens.current;
    const doc = chip?.ownerDocument;
    const view = doc?.defaultView;
    if (!chip || !doc || !view) return;
    // A page with no frames (a test DOM) waits a task instead.
    const frame = (run: () => void) =>
      typeof view.requestAnimationFrame === "function" ? view.requestAnimationFrame(run) : view.setTimeout(run, 0);
    frame(() =>
      frame(() => {
        if (opens.current !== closedAt) return;
        const active = doc.activeElement;
        if (!active || active === doc.body || active.closest(".acpmux-cols")) chip.focus({ preventScroll: true });
      }),
    );
  };
  // A pick of another model (with level, Fast or provider) lands at once; its check shows until the
  // session reports the model (the Fast switch keeps the menu open on it).
  type Pending = { model: QuickModel; viaSearch: boolean };
  const [pending, setPendingState] = useState<Pending>();
  const pendingRef = useRef<Pending | undefined>(undefined);
  const setPending = (next: Pending | undefined) => {
    pendingRef.current = next;
    setPendingState(next);
  };
  // A reset in render (the menu opening, a harness change) sets the state alone: no ref is written while
  // rendering. The ref follows it before the next event reads it.
  useLayoutEffect(() => {
    pendingRef.current = pending;
  }, [pending]);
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
    const chip = button.current ?? triggerRef.current;
    if (!open || !chip) return;
    const box = chip.getBoundingClientRect();
    const column = chip.ownerDocument.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
    const left = column?.left ?? 0;
    const right = column?.right ?? chip.ownerDocument.defaultView?.innerWidth ?? box.right;
    const endHalf = box.left + box.width / 2 > (left + right) / 2;
    setAlign(rowPackedToEnd(chip) || endHalf ? "end" : "start");
  }, [open, triggerRef]);
  // `open`: each opening is a new anchor, with nothing pinned yet.
  const anchor = useMemo(() => chipAnchor(buttonElement), [buttonElement, open]);
  const { families, current, effort, fast, auth, search, setup } = menu;
  const account = menu.ownModel ? undefined : menu.account;
  const accounts = useAccountList(open, account);
  const [addingAccount, setAddingAccount] = useState(false);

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
  // The avatar the account card hangs from: state, since the card reads it in render.
  const [profileButton, setProfileButton] = useState<HTMLButtonElement | null>(null);
  // The running model's level or Fast shows at once, until the session reports its own.
  const [held, setHeld] = useState<{ key: string; effort?: string; fast?: boolean }>();
  // The query a level or Fast was picked by hand under: that pick, not the query's named level, shows.
  const [handPickedUnder, setHandPickedUnder] = useState<string>();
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
  // once (tabbed, below). A keystroke that only removes rows glides the rest up; one that adds fades them in.
  const flipSlots = useRef<Map<string, number>>(new Map());
  const flipQuery = useRef(query);
  const flipTab = useRef(tab);
  // The entry each row element showed at the last pass: the list keeps an element at its place and
  // gives it another entry (ListWindow), and a glide or fade it ran was the old entry's.
  const flipShown = useRef(new WeakMap<HTMLElement, string>());
  useLayoutEffect(() => {
    const list = modelsList.current;
    if (!list) {
      flipSlots.current = new Map();
      flipQuery.current = query;
      flipTab.current = tab;
      return;
    }
    const typed = flipQuery.current !== query;
    // Another tab is another list: a model it shares (a starred one under its harness) is there at once,
    // never gliding from its slot in the old list.
    const tabbed = !typed && !query && flipTab.current !== tab;
    flipQuery.current = query;
    flipTab.current = tab;
    // Each keystroke shows its matches from the top, the first heading too.
    if (typed) list.scrollTop = 0;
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
    rows.forEach((row, at) => {
      const key = row.dataset.flip ?? "";
      const shown = flipShown.current.get(row);
      flipShown.current.set(row, key);
      if (shown !== undefined && shown !== key) {
        row.removeAttribute("data-flipping");
        row.removeAttribute("data-entering");
      }
      const { slot, height } = places[at]!;
      slots.set(key, slot);
      if (reduced || tabbed || before.size === 0) return;
      const was = before.get(key);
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
  // The names' font this open read (the width effect below).
  const openFont = useRef<string | undefined>(undefined);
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
    },
    [ownWidth, natural],
  );
  // Menu height: the person's own (drag on the edge away from the chip), else its rows' height up to the
  // stylesheet's cap; never past the popup's room.
  const ownHeight = useModelMenuHeight();
  const heightOf = useCallback(
    (popup: HTMLElement | null | undefined) => {
      const frame = popup?.querySelector<HTMLElement>(":scope > .acpmux-cols-frame");
      if (!frame || dragging.current) return;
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
      frame.style.height = "";
      frame.style.maxHeight = "";
    },
    [ownHeight, natural],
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
  // The names' content as a short key, read once a list (cmux#74194: every name joined, on each render).
  const namesContent = useMemo(() => namesKeyOf(names), [names]);
  const namesKey = `${namesContent}\u0001${fontLoads}`;
  // Every row the effort column can show for every model of every tab (catalog levels, Ultracode where
  // the harness offers it, the running chat's levels, providers, Fast): the column takes the widest once,
  // so it never moves as the highlight changes model (effortColumnWidth).
  const effortLabels = useMemo(() => {
    const texts = new Set<string>();
    const providers = new Set<string>();
    for (const choice of effort?.levels ?? []) if (!isDefaultChoice(choice)) texts.add(choice.name);
    let anyFast = !!fast;
    for (const family of list)
      for (const model of [...family.models, ...family.more]) {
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
      }
    const labels: EffortLabel[] = [
      ...[...texts].map((text) => ({ text, mark: "check" as const })),
      ...[...providers].map((text) => ({ text, mark: "check" as const, provider: true })),
      ...(anyFast ? [{ text: t("picker.chipFast"), mark: "switch" as const }] : []),
    ];
    return labels;
  }, [list, effort?.levels, fast, t]);
  // Sorted like the names: the rail's order is not the column's width.
  const effortKey = effortLabels
    .map((label) => label.text)
    .sort()
    .join("\u0000");
  useLayoutEffect(() => {
    widthOf(popupNode);
    const column = popupNode?.ownerDocument.querySelector(CHAT_COLUMN);
    if (!column || typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => widthOf(popupNode));
    observer.observe(column);
    return () => observer.disconnect();
  }, [widthOf, popupNode]);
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
  // A key reads the search's matches (the index's, the same array for a query read before), their
  // groups and rows once; a render that changes neither (the highlight, a streaming reply) reads none
  // of the matches again. "o" matches most of a router's catalog.
  // Each harness's matches are made into rows only where the list reads them (QuickSearchSection): "o"
  // makes the rows the menu draws, not the thousand it matched.
  const find = search?.find;
  const findSections = search?.sections;
  const sections = useMemo(
    () => (!query || !find ? undefined : (findSections?.(query) ?? sectionsOfRows(find(query)))),
    [query, find, findSections],
  );
  const runningFamily = families.current;
  const searchList = useMemo(
    () => (sections ? keptSearchList(sections, list, runningFamily) : undefined),
    [sections, list, runningFamily],
  );
  const isRunning = (model: QuickModel) =>
    model.family === families.current && (model.id === current || runsOffers(model, current));
  const typed = query !== "";
  // The list: a search's matches under their family's name, else the tab's models, then Legacy ones.
  const tabRows = useMemo<readonly QuickModel[]>(() => {
    if (searchList) return [];
    const listed = shown ? [...shown.models, ...shown.more] : [];
    const runs = (model: QuickModel) =>
      model.family === runningFamily && (model.id === current || runsOffers(model, current));
    // Only beside other rows: a tab listing none (a harness that picks its own model) keeps its note.
    if (!typed && current && shown?.id && shown.id === runningFamily && listed.length > 0 && !listed.some(runs))
      // Named as the chip names it ("Fable 5.2 · 1M context"), not by its id ("claude-fable-5-2[1m]").
      listed.unshift({ id: current, name: modelIdName(current, t), family: shown.id });
    return listed;
  }, [searchList, typed, shown, current, runningFamily, t]);
  // The models column: a search's groups, each made when read, else the tab's rows. Rows listed twice under
  // one name (two routes of one model) show their model id under the name, so variants read apart
  // (Lawrence 2026-11-05; `twin`).
  const rows = useMemo(() => searchList ?? plainModelList(tabRows), [searchList, tabRows]);
  const runningIndex = rows.findRow(
    isRunning,
    families.current,
    (model) => model.id === current || !!model.offers?.some((offer) => offer.id === current),
  );
  // A started chat's pick of another harness's model, held for its next message (forkHold.ts): its row is
  // checked and the settings column shows the held effort and Fast.
  const heldFor = families.held;
  const isHeld = (model: QuickModel) =>
    !!heldFor && model.family === heldFor.family && heldFor.id !== undefined && model.id === heldFor.id;
  const heldIndex = heldFor ? rows.findRow(isHeld, heldFor.family, (model) => model.id === heldFor.id) : -1;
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
      setProfileOpen(false);
      setModelHl(-1);
      setHeld(undefined);
      setPendingState(undefined);
      setChosenLevel(undefined);
      setHandPickedUnder(undefined);
      setFastOffFor(undefined);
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
    }
  }

  // Until arrows or pointer move it, the running model's row is shown, else the first: the settings column never sits empty.
  // A locked Cloud tab (no connection) shows its first model's levels and Fast muted, keeping the local picker's size.
  const locked = !query && !!shown?.locked;
  const firstIndex = locked && rows.rowCount > 0 ? 0 : rows.findRow((model) => !model.disabled);
  // The chat's own tab with no row for the running model (catalog not loaded, or lacking a newer model) still shows the session's levels and Fast. The first row never stands in: Fast there landed that model (Leo 2026-11-20: Fast on a Codex chat "turned it to terra").
  // A session that has not named its model yet is the same case (#48444: a level switched the model).
  const sessionRow: QuickModel | undefined =
    runningIndex < 0 && families.current && (current || effort || fast) && (!shown || shown.id === families.current)
      ? { id: current ?? "", name: current ? modelIdName(current, t) : "", family: families.current }
      : undefined;
  // A search leads with its first match, which Enter lands.
  const hl =
    modelHl >= 0 && modelHl < rows.rowCount
      ? modelHl
      : heldIndex >= 0
        ? heldIndex
        : runningIndex >= 0
          ? runningIndex
          : sessionRow && !query
            ? -1
            : firstIndex;
  const focus = hl >= 0 ? rows.row(hl) : sessionRow;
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
    if (runs(model)) return sessionLevels;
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
    !!model.fast ||
    (fastOffFor !== `${model.family}\u0000${model.id}` && !!(held?.fast ?? fast?.checked) && !!model.canFast);
  // Lowest first: Low up to Max, then Ultracode (Lucas 2026-11-12).
  const ladder = focus ? levelsOf(focus) : [];
  // The key includes the names' font, so density, Text Size or font changes re-measure on next open; a loading web font re-measures once loaded.
  // The effort column is measured from a level row: with none shown, the width is kept and re-measured when one draws.
  const tuneHasLevels = ladder.length > 0;
  // One fixed default height in every chat (Lucas 2026-11-12: "we should have a default fixed height"): search row, six levels (Low to Ultracode) and Fast, measured from drawn rows so it follows density and text size. More levels scroll between heading and Fast; providers scroll under the levels. An edge drag sets the person's own height.
  useLayoutEffect(() => {
    if (!open) {
      openFont.current = undefined;
      return;
    }
    // The names' font, read once an open has drawn a name (it changes on next open): a key that moves
    // the highlight reads no style.
    if (!openFont.current) openFont.current = menuNameFont(modelsList.current) || undefined;
    const key = `${namesKey}\u0001${effortKey}\u0001${openFont.current ?? ""}`;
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
  const mine = focusRuns && held?.key === focusKey ? held : undefined;
  // The held pick when it is the shown model (or a provider): one picked here, else the chat's pick of another harness's model held for its next message, with effort and Fast.
  const picked =
    pending &&
    focus &&
    (keyOf(pending.model) === focusKey || focus.offers?.some((o) => keyOf(o) === keyOf(pending.model)))
      ? pending.model
      : !pending && focus && heldFor && isHeld(focus)
        ? {
            ...focus,
            ...(heldFor.effort ? { effort: heldFor.effort } : {}),
            ...(heldFor.fast ? { fast: true } : {}),
          }
        : undefined;
  // A search naming a level or Fast ("opus 5.5 medium fast", Lawrence 2026-11-10: "we should communicate
  // this better (that medium is selected)"; "codex sol high", Leo: "it should highlight the path"): the settings column shows what Enter lands, level checked and lit, Fast on.
  const named =
    query && focus && !picked && handPickedUnder !== query && (focus.effort || focus.fast) ? focus : undefined;
  const level =
    picked?.effort ??
    named?.effort ??
    mine?.effort ??
    (focus ? (focusRuns ? effort?.current : (focus.effort ?? carriedLevel(focus))) : undefined);
  // A level shows a check when really chosen: the session's, or picked here.
  const levelChosen = focusRuns || !!picked?.effort || !!named?.effort;
  const canLandEffort = focusRuns ? !!effort : menu.inlineEffort === true;
  const offers = focus?.offers && focus.offers.length > 1 ? focus.offers : [];
  const runningOffer = picked
    ? focus?.offers?.find((offer) => keyOf(offer) === keyOf(picked))
    : focus?.offers?.find((offer) => offer.id === current && focus.family === families.current);
  const fastShown = focus ? (focusRuns ? !!fast : !!focus.canFast) : false;
  const fastOn = picked
    ? !!picked.fast
    : named?.fast
      ? true
      : (mine?.fast ?? (focus ? (focusRuns ? !!fast?.checked : carriedFast(focus)) : false));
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

  // The models list's highlighted row is followed by its window (ListWindow `active`).
  useRowInView(railList, tab);

  const close = () => finish(false, true);
  /// A row's star takes no room: on hover it shows at the row's end if name and check leave room, else replaces the check (or draws over the name's end on a row without one) (Lucas 2026-11-11: "instead of reserving space for the star ... replace the checkmark with the star on hover"). A name the star would cover shows its tooltip at once ("instantly show the hidden name if the star hides it"). Rows are measured (reads, then writes) when rows or column width change, so marks are set before the pointer arrives.
  const markStarRooms = useCallback((list: HTMLElement | null) => {
    if (!list) return;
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
    for (const { row, name, cover } of marks) {
      if (cover) row.dataset.starCover = cover;
      else delete row.dataset.starCover;
      if (name) name.toggleAttribute("data-tooltip-force", cover === "name");
    }
  }, []);
  // The rows the window draws (a key, a scroll) get their marks as they are drawn (ListWindow
  // `onDrawn`); all drawn rows again when the column's width or the checked row changes.
  const markDrawnRows = useCallback(() => markStarRooms(modelsList.current), [markStarRooms]);
  useLayoutEffect(() => {
    const list = modelsListElement;
    if (!open || !list) return;
    markStarRooms(list);
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => markStarRooms(list));
    observer.observe(list);
    return () => observer.disconnect();
  }, [open, modelsListElement, pending, current, markStarRooms]);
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
    const { effort: _effort, fast: _fast, ...base } = model;
    const pick: Pending = {
      model: { ...base, ...(choice.effort ? { effort: choice.effort } : {}), ...(choice.fast ? { fast: true } : {}) },
      viaSearch: !!query,
    };
    setPending(pick);
    if (pick.viaSearch && menu.search) menu.search.pick(pick.model);
    else menu.families.onPick(pick.model);
  };
  /// The level another model lands with: the carried one; none when no level can land.
  const inheritedLevel = (model: QuickModel) => (menu.inlineEffort === true ? carriedLevel(model) : undefined);
  const pickModel = (index: number) => {
    const model = rows.row(index);
    if (!model || model.disabled) return;
    setModelHl(index);
    setTuneHl(0);
    // The model already picked in this opening: a click again keeps its level and Fast (#50998).
    if (pending && keyOf(pending.model) === keyOf(model) && !model.effort && !model.fast) return;
    // The running model again: nothing to land unless a search named a level or Fast. With another harness's model held, or another picked in this opening, it is a new pick: it drops the hold and lands the running model back.
    if (isRunning(model) && !model.effort && !model.fast) {
      const repick = heldFor || !!pending;
      setPending(undefined);
      if (repick) menu.families.onPick(model);
      return;
    }
    hold(model, { effort: model.effort ?? inheritedLevel(model), fast: carriedFast(model) });
    // Fast switched off on this row before its pick: the chat's own Fast goes off too.
    if (fastOffFor === keyOf(model) && !model.fast && model.family === families.current && fast?.checked)
      fast.onChange(false);
  };
  const pickLevel = (value: string) => {
    if (!focus || focusOff || !canLandEffort) return;
    setChosenLevel(value);
    setHandPickedUnder(query);
    if (focusRuns && effort && !picked) {
      setHeld({ ...mine, key: focusKey, effort: value });
      effort.onPick(value);
      return;
    }
    hold(picked ?? focus, { effort: value, fast: fastOn });
  };
  /// Fast is a switch, also when it lands another model with Fast.
  const toggleFast = () => {
    if (!focus || focusOff) return;
    setHandPickedUnder(query);
    const on = !fastOn;
    // A pick lands Fast only on (a combo never turns it off); off on a running model goes through the session, even right after a pick here.
    if (focusRuns && fast) {
      setHeld({ ...mine, key: focusKey, fast: on });
      fast.onChange(on);
      if (picked && pending) {
        const { fast: _fast, ...rest } = picked;
        setPending({ ...pending, model: on ? { ...rest, fast: true } : rest });
      }
    } else if (!picked && !on) {
      // Off on a merely shown model: nothing lands; its pick lands without Fast.
      setFastOffFor(focusKey);
    } else {
      if (!picked) setFastOffFor(undefined);
      hold(picked ?? focus, { ...(picked?.effort ? { effort: picked.effort } : {}), fast: on });
    }
  };
  /// A provider of the shown model keeps the level and Fast picked here.
  const pickOffer = (offer: QuickModel) => {
    if (focusOff) return;
    hold(offer, { ...(picked?.effort ? { effort: picked.effort } : {}), fast: fastOn });
  };
  const runTune = (index: number) => {
    const row = tuneRows[index];
    if (!row) return;
    if (row.kind === "level") return pickLevel(row.choice.id);
    if (row.kind === "offer") return pickOffer(row.offer);
    return toggleFast();
  };
  /// A rail tab: a family whose one route only starts its harness starts it, as the old rail did.
  const showTab = (index: number) => {
    const entry = tabs[index];
    if (!entry) return;
    const family = leadRoute(entry, families.current);
    if (entry.routes.length === 1 && family.launch && !family.note) {
      close();
      families.onLaunch?.(family.id);
      return;
    }
    setTab(family.id);
    setQuery("");
    setProfileOpen(false);
    setTuneHl(0);
    setModelHl(-1);
  };
  /// Arrows only show a tab: a launch-only one starts on click, never on a pass.
  const moveTab = (index: number) => {
    const entry = tabs[index];
    if (!entry) return;
    setTab(leadRoute(entry, families.current).id);
    setQuery("");
    setProfileOpen(false);
    setTuneHl(0);
    setModelHl(-1);
  };
  // A pick in the card's Harness section stays on the card, which now shows that harness's accounts.
  const showRoute = (route: QuickFamily) => {
    if (route.launch && !route.note) {
      close();
      families.onLaunch?.(route.id);
      return;
    }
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
        if (step > 0 && updateAction.current && (rows.rowCount === 0 || hl === rows.rowCount - 1)) {
          updateAction.current.focus();
          updateAction.current.scrollIntoView?.({ block: "nearest" });
          return;
        }
        if (rows.rowCount) setModelHl(clamp((hl < 0 ? (step > 0 ? -1 : rows.rowCount) : hl) + step, rows.rowCount));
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
      if (launchOnly && (col === 0 || rows.rowCount === 0)) {
        onOpenChange(false);
        families.onLaunch?.(launchOnly.id);
        return;
      }
      // Return commits: it lands the highlighted row and closes the menu.
      if (col === 2 && tuneKeys) runTune(tuneHl);
      else if (col === 1 && focus && !picked) pickModel(hl);
      close();
      return;
    }
    // 1 to 9 on an empty field pick the tab's rows, as in the list menu.
    if ((commandDigit || !query) && /^[1-9]$/.test(event.key)) {
      const index = Number(event.key) - 1;
      if (!rows.row(index)) return;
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
      if (rows.rowCount) setModelHl(command === "list.first" ? 0 : rows.rowCount - 1);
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
  const activeAccount = onChatTab
    ? accounts.list?.accounts.find((choice) => choice.id === accounts.list?.active)
    : undefined;
  // No route bound on the chat's own harness: show the sign-in acpmux reports (SR2, subscription, API key), never a "CLI login" a launcher harness lacks (cmux#63167).
  // Only while the chat is known to be on its default: routes read with none bound (or none to read, a Cloud chat), and no account picked in this opening, whose agent has not reported yet.
  const onDefault = !account || (!!accounts.list && !accounts.list.active && !accounts.picked);
  const signIn = onChatTab && !activeAccount && onDefault ? signInName(menu.signIn) : undefined;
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
  const signedOut = (!!owner?.note && !!owner.logIn) || (authAppliesToOwner && !!auth && canSessionLogin(auth.verdict));
  // No harness (empty Starred tab) or one this Mac lacks: no account to open. Empty Starred draws a plain person ring, not a button; a missing harness draws nothing. The corner keeps the avatar's size so nothing moves.
  const avatarShown = !!owner && !owner.setUp;
  const routeFace: Face | undefined = hasOtherRoutes && owner ? { id: owner.id, name: owner.name } : undefined;
  const face: Face | undefined = signedOut
    ? undefined
    : onChatTab && activeAccount
      ? faceOf(activeAccount, t("picker.harnessLogin"))
      : signIn
        ? faceOf(undefined, signIn)
        : (routeFace ?? faceOf(undefined, t("picker.harnessLogin")));
  const ownerName = ownerTab?.name ?? owner?.name ?? "";
  // The tab's brand mark when its routes are other products (Gemini for Antigravity, Lucas 2026-11-25), else the route's own.
  const badge = ownerTab?.mark ?? owner?.mark ?? owner?.id;
  const login = t("picker.harnessLogin");
  // A row's detail: the account's kind. The harness's own login adds nothing.
  const kindLabel = (kind: string | undefined) =>
    kind === "direct-api-key" ? t("turn.signIn.keyLabel") : isModelRouterKind(kind) ? t("picker.provider") : undefined;
  const faceName = signedOut
    ? ((owner?.logInLabel ? owner.note : undefined) ?? t("picker.notSignedIn"))
    : onChatTab && activeAccount
      ? activeAccount.name
      : (signIn ?? (hasOtherRoutes && owner ? owner.name : login));
  // The harness by its own name ("Claude Code (sr2 internal)"), not its tab's ("Claude Code"), unless the name above already is it.
  const accountHarness = owner && faceName !== owner.name ? owner.name : ownerName;
  const faceDetail = signedOut
    ? owner?.logInLabel
      ? ownerName
      : t("picker.signInToUse", { harness: ownerName })
    : [onChatTab && activeAccount ? kindLabel(activeAccount.kind) : undefined, accountHarness]
        // Never the name again under itself ("Claude Code / Claude Code", cmux#66053): a harness
        // whose default route is named as the harness has nothing more to say there.
        .filter((part) => !!part && part !== faceName)
        .join(" · ");
  const chatChoices = (accounts.list?.accounts ?? []).filter(
    (choice) =>
      choice.kind === "direct-subscription" ||
      choice.kind === "direct-api-key" ||
      isModelRouterKind(choice.kind) ||
      choice.id === accounts.list?.active,
  );
  // Add account… is on every harness's card: the chat's own adds to the family its routes serve, another to its tab's. A signed-out harness offers an API key instead.
  const appAccounts = useChatAccounts();
  const addAccount = account?.accounts.add ?? appAccounts?.add;
  const addFamily = (onChatTab ? accounts.list?.family : undefined) ?? owner?.accountFamily;
  const canAdd = !!addAccount && !!addFamily;
  const [adding, setAdding] = useState<{ family: string; apiKey: boolean; harness: string; name: string }>();
  // The sign-ins the sheet runs: this Mac's (a chat elsewhere has none; its card signs in there).
  const accountSignIn = account?.accounts.signIn ?? appAccounts?.signIn;
  const accountLogIn = account?.accounts.logIn ?? appAccounts?.logIn;
  const openAdd = () => {
    if (!addFamily) return;
    close();
    setAdding({
      family: addFamily,
      apiKey: signedOut && !accountLogIn,
      harness: owner?.id ?? addFamily,
      name: owner?.name ?? ownerName,
    });
    setAddingAccount(true);
  };
  /// An account switches in place: the card folds back to the avatar and the menu stays.
  const pickAccount = (routeId: string | null) => {
    setProfileOpen(false);
    // Return on a card row unmounts the focused row: keyboard goes back to the search field.
    focusRoute(field.current, "person", "an account picked on the card: back to the search field", {
      preventScroll: true,
    });
    accounts.pick(routeId);
  };
  // The card keeps two levels apart: the harnesses of this tab (its routes: transports, launch
  // setups such as `claude-sr2`), the one shown checked, then the accounts of that harness. One
  // list of both read a harness as an account, and Add account added to whichever harness the card
  // was on (an sr2 chat's Add account opened sr2's terminal sign-in, not a Claude account).
  type Other = {
    key: string;
    face: Face;
    name: string;
    detail?: string;
    disabled?: boolean;
    current?: boolean;
    /** What a pick shows or switches to: one of the tab's routes, or an account (null: the harness's own login). Data, not a
     * callback: the rows read it in render, and a callback that reaches the menu's refs would make the compiler skip the menu. */
    target: { route: QuickFamily } | { account: string | null };
  };
  const pickOther = (other: Other) => {
    if ("route" in other.target) showRoute(other.target.route);
    else pickAccount(other.target.account);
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
            target: { route },
          }))
      : [];
  // The shown harness's accounts it is not on: on the chat's own harness, the chat's other accounts, CLI login included.
  const others: Other[] = [
    // A signed-out or expired login still lists the chat's saved accounts: switching is the way out.
    ...(onChatTab && accounts.list
      ? [
          // Back to default only unbinds the chat; a workspace or family route still applies.
          ...(accounts.list.active
            ? [
                {
                  key: "login",
                  face: faceOf(undefined, login),
                  name: login,
                  disabled: accounts.list.scope !== "chat",
                  target: { account: null },
                },
              ]
            : []),
          ...chatChoices
            .filter((choice) => choice.id !== accounts.list?.active)
            .map((choice) => {
              const detail = kindLabel(choice.kind);
              return {
                key: `account:${choice.id}`,
                face: faceOf(choice, choice.name),
                name: choice.name,
                ...(detail ? { detail } : {}),
                target: { account: choice.id },
              };
            }),
        ]
      : []),
  ];
  const accountsLoading = onChatTab && !!account && !accounts.list;
  const canSignIn = signedOut && (!!owner?.logIn || (authAppliesToOwner && !!auth?.onLogin));
  const hasAuthLogin = !!ownerAuthNote && canSessionLogin(auth!.verdict) && !!auth!.onLogin;

  // The account card is its own popover under the avatar, floating over the menu (cmux#66053): the menu keeps its size and all models and providers stay reachable. In the menu's flow (cmux#63232) it cut the lists off. Rendered inside the frame so its presses and keys reach the frame's handlers.
  const card = (
    <Popover
      open={open && profileOpen && avatarShown}
      onOpenChange={(next, details) => {
        // A press elsewhere in the menu closes the card through the frame (on the avatar it toggles); outside the menu it closes the menu. Escape closes the card alone.
        if (!next && details?.escape) setProfileOpen(false);
      }}
      anchor={open && profileOpen ? profileButton : null}
      label={`${ownerName} · ${t("picker.account")}`}
      className="acpmux-cols-card"
      side="bottom"
      align="start"
      initialFocus={false}
      finalFocus={false}
    >
      <div className="acpmux-cols-card-body">
        <div className="acpmux-cols-card-head">
          <Avatar face={face} size={32} {...(badge ? { badge } : {})} />
          <span className="acpmux-cols-card-who">
            <span className="acpmux-cols-card-name">{faceName}</span>
            {faceDetail && <span className="acpmux-cols-detail">{faceDetail}</span>}
          </span>
        </div>
        {ownerAuthNote && (
          <div className="acpmux-cols-auth">
            <span>{ownerAuthNote}</span>
            {(hasAuthLogin || auth!.onRefresh) && (
              <div className="acpmux-cols-auth-actions">
                {hasAuthLogin && (
                  <button
                    type="button"
                    className="acpmux-cols-update-action"
                    onPointerDown={(event) => event.preventDefault()}
                    onClick={() => {
                      close();
                      auth!.onLogin?.();
                    }}
                  >
                    {authLoginText(auth!.verdict, t)}
                  </button>
                )}
                {auth!.onRefresh && (
                  <button
                    type="button"
                    className="acpmux-cols-update-action"
                    onPointerDown={(event) => event.preventDefault()}
                    onClick={() => auth!.onRefresh?.()}
                  >
                    {t("harnesses.checkAgain")}
                  </button>
                )}
              </div>
            )}
          </div>
        )}
        {canSignIn && !hasAuthLogin && (
          <div className="acpmux-cols-card-cta">
            <button
              type="button"
              className="acpmux-cols-signin"
              onPointerDown={(event) => event.preventDefault()}
              onClick={() => {
                close();
                if (owner?.logIn) owner.logIn();
                else auth?.onLogin?.();
              }}
            >
              {owner?.logInLabel ?? t("picker.signInTo", { harness: ownerName })}
            </button>
          </div>
        )}
        {harnessRows.length > 0 && (
          <>
            <hr className="acpmux-cols-sep" />
            <div className="acpmux-cols-card-list" role="group" aria-label={t("picker.harnessSection")}>
              <div className="acpmux-cols-caption">{t("picker.harnessSection")}</div>
              {harnessRows.map((row) => (
                <DrivenRow
                  tabbable
                  key={row.key}
                  kind="button"
                  aria-current={row.current ? true : undefined}
                  className="acpmux-cols-row"
                  title={row.detail ? `${row.name} · ${row.detail}` : row.name}
                  onPick={() => {
                    if (!row.current) pickOther(row);
                  }}
                >
                  <Avatar face={row.face} size={20} />
                  <span className="acpmux-cols-name">{row.name}</span>
                  {row.detail && <span className="acpmux-cols-detail">{row.detail}</span>}
                  <span className="acpmux-cols-check">{row.current && <CheckIcon />}</span>
                </DrivenRow>
              ))}
            </div>
          </>
        )}
        {(others.length > 0 ||
          accountsLoading ||
          accounts.switchFailed ||
          canAdd ||
          (signedOut && authAppliesToOwner && !ownerAuthNote && auth?.onRefresh)) && (
          <>
            <hr className="acpmux-cols-sep" />
            <div className="acpmux-cols-card-list">
              {(others.length > 0 ||
                accountsLoading ||
                accounts.switchFailed ||
                (canAdd && harnessRows.length > 0)) && (
                <div className="acpmux-cols-caption">
                  {harnessRows.length > 0
                    ? t("picker.accountsOn", { harness: harnessName })
                    : t("picker.otherAccounts", { harness: ownerName })}
                </div>
              )}
              {onChatTab && accounts.switchFailed && (
                <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                  {t("picker.accountSwitchFailed")}
                </div>
              )}
              {accountsLoading && (
                <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                  {accounts.failed ? t("picker.accountFailed") : "…"}
                </div>
              )}
              {others.map((other) => (
                <DrivenRow
                  tabbable
                  key={other.key}
                  kind="button"
                  aria-disabled={other.disabled ? true : undefined}
                  className="acpmux-cols-row"
                  title={other.detail ? `${other.name} · ${other.detail}` : other.name}
                  onPick={() => {
                    if (!other.disabled) pickOther(other);
                  }}
                >
                  <Avatar face={other.face} size={20} />
                  <span className="acpmux-cols-name">{other.name}</span>
                  {other.detail && <span className="acpmux-cols-detail">{other.detail}</span>}
                </DrivenRow>
              ))}
              {canAdd && (
                <DrivenRow tabbable kind="button" className="acpmux-cols-row acpmux-cols-add" onPick={openAdd}>
                  <span className="acpmux-cols-addicon">
                    <PlusIcon />
                  </span>
                  <span className="acpmux-cols-name">
                    {signedOut && !accountLogIn
                      ? t("picker.useApiKey")
                      : harnessRows.length > 0
                        ? t("picker.addAccountTo", { harness: harnessName })
                        : t("picker.addAccountMore")}
                  </span>
                </DrivenRow>
              )}
              {signedOut && authAppliesToOwner && !ownerAuthNote && auth?.onRefresh && (
                <DrivenRow tabbable kind="button" className="acpmux-cols-row" onPick={() => auth.onRefresh?.()}>
                  <span className="acpmux-cols-name">{t("harnesses.checkAgain")}</span>
                </DrivenRow>
              )}
            </div>
          </>
        )}
      </div>
    </Popover>
  );

  // A row's pick and star: one identity each, so a memo row draws again only when its own data changes.
  const pickRow = useStableCallback((index: number) => {
    setCol(1);
    pickModel(index);
  });
  const stars = families.stars;
  const starRow = useStableCallback((model: QuickModel) => stars?.toggle(model));

  // The models column's entries: a search's harness headings and their matches, else the tab's rows.
  // Only those near the viewport are drawn (ListWindow): "o" matches most of a router's catalog.
  const activeEntry = hl < 0 ? -1 : rows.entryOfRow(hl);
  const estimateEntry = useCallback(
    (index: number) =>
      !rows.heading(index)
        ? MODEL_LIST_ESTIMATES.row
        : index === 0
          ? MODEL_LIST_ESTIMATES.firstHeading
          : MODEL_LIST_ESTIMATES.heading,
    [rows],
  );
  const models = (
    <ListWindow
      scroller={modelsListElement}
      keys={rows}
      estimate={estimateEntry}
      active={activeEntry}
      listKey={`${tab}\u0000${query}`}
      onDrawn={markDrawnRows}
      render={(index) => {
        const entry = rows.entry(index);
        if ("model" in entry) {
          const { model, row } = entry;
          return (
            <ModelRow
              model={model}
              index={row}
              highlighted={row === hl}
              chosen={isChosen(model)}
              twin={rows.twin(row)}
              usedLook={used && isRunning(model) ? used : undefined}
              starred={stars ? stars.has(model) : undefined}
              onPickRow={pickRow}
              onStar={starRow}
            />
          );
        }
        const group = entry.group;
        return (
          <GroupHeading
            id={group.id}
            name={group.name}
            note={group.note}
            mark={list.find((family) => family.id === group.row(0).family)?.mark}
          />
        );
      }}
    />
  );

  // A settings row picked: the keyboard moves to it, then it lands (`SettingsRow`).
  const focusTune = (index: number) => {
    setCol(2);
    setTuneKeys(false);
    setTuneHl(index);
  };

  const tabEmpty = !query && !!shown && !shown.cloudSoon && rows.rowCount === 0;
  return (
    <>
      <button
        ref={holdButton}
        type="button"
        className="ui-button acpmux-picker-button"
        data-menu={chip["data-menu"]}
        data-popup-open={open ? "" : undefined}
        aria-label={chip.label}
        title={chip.title}
        data-tooltip-shortcut={chip["data-tooltip-shortcut"]}
        {...press}
        // A mouse press never focuses the chip, as in the list menu: a press that closes the menu and lands a pick leaves the keyboard in the prompt.
        onPointerDown={(event) => {
          press.onPointerDown(event);
          if (isMousePress(event)) event.preventDefault();
        }}
        // The closed chip opens on ArrowDown too, as the list menu did.
        onKeyDown={(event) => {
          if (event.key !== "ArrowDown" || open) return;
          event.preventDefault();
          onOpenChange(true);
        }}
      >
        {children}
      </button>
      <Popover
        id={press["aria-controls"]}
        open={open}
        onOpenChange={(next, details) => {
          // Escape first closes the account card, then clears a search, then closes the menu.
          if (!next && details?.escape && (profileOpen || query)) {
            if (profileOpen) setProfileOpen(false);
            else {
              setQuery("");
              setModelHl(-1);
              setCol(1);
              setTuneHl(0);
            }
            return;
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
        {/* ui-allow: Up, Down, Left, Right and Return move through the columns, as in a column browser. */}
        {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- the field's keys bubble here: arrows move the columns */}
        <div
          ref={frameRef}
          className="acpmux-cols-frame"
          onKeyDown={keyDown}
          // A press outside the avatar and its card closes the card. No press takes the keyboard from the search field (caption, note, gap), except on a column's scroll bar.
          onPointerDown={(event) => {
            const target = event.target as Element;
            if (profileOpen && !target.closest?.(".acpmux-cols-corner, .acpmux-cols-card")) setProfileOpen(false);
            if (
              target !== field.current &&
              !target.classList?.contains("acpmux-cols-list") &&
              !target.classList?.contains("acpmux-cols-tune-scroll")
            )
              event.preventDefault();
          }}
        >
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
                    ref={setProfileButton}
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
                {!query && shown?.note && rows.rowCount > 0 && shown.setUp && (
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
                {models}
                {query && rows.rowCount === 0 && (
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
                    {ladder.map((choice, at) => (
                      <SettingsRow
                        key={choice.id}
                        index={at}
                        highlighted={col === 2 && at === tuneHl}
                        checked={levelChosen && choice.id === level}
                        disabled={focusOff || !canLandEffort}
                        lit={!!named?.effort && choice.id === named.effort}
                        onFocusRow={focusTune}
                        onLand={() => pickLevel(choice.id)}
                      >
                        <span className="acpmux-cols-name">{choice.name}</span>
                        <span className="acpmux-cols-check">{levelChosen && choice.id === level && <CheckIcon />}</span>
                      </SettingsRow>
                    ))}
                    {offers.length > 0 && <div className="acpmux-cols-caption">{t("picker.provider")}</div>}
                    {offers.map((offer, at) => (
                      <SettingsRow
                        key={offer.id}
                        index={ladder.length + at}
                        highlighted={col === 2 && ladder.length + at === tuneHl}
                        checked={offer === runningOffer}
                        disabled={focusOff || !!offer.disabled}
                        title={`${offer.provider} · ${offer.id}`}
                        onFocusRow={focusTune}
                        onLand={() => pickOffer(offer)}
                      >
                        <span className="acpmux-cols-name acpmux-cols-provider">{offer.provider}</span>
                        <span className="acpmux-cols-check">
                          {offer === runningOffer ? (
                            <CheckIcon />
                          ) : used && offer.id === current && focus.family === families.current ? (
                            <UsedMark look={used} />
                          ) : null}
                        </span>
                      </SettingsRow>
                    ))}
                  </>
                )}
              </div>
              {focus && fastShown && (
                <div className="acpmux-cols-tune-foot">
                  <SettingsRow
                    index={ladder.length + offers.length}
                    highlighted={col === 2 && ladder.length + offers.length === tuneHl}
                    checked={fastOn}
                    disabled={focusOff}
                    kind="switch"
                    lit={!!named?.fast}
                    onFocusRow={focusTune}
                    onLand={toggleFast}
                  >
                    <span className="acpmux-cols-name">{t("picker.chipFast")}</span>
                    <span className="acpmux-cols-switch" data-on={fastOn ? "" : undefined} aria-hidden="true" />
                  </SettingsRow>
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
              }}
            />
          ) : (
            menu.update && (
              <>
                <hr className="acpmux-cols-sep" />
                <div className="acpmux-cols-update">
                  <span>{menu.update.text}</span>
                  <button
                    ref={updateAction}
                    type="button"
                    className="acpmux-cols-update-action"
                    onKeyDown={(event) => {
                      if (event.key !== "ArrowUp") return;
                      event.preventDefault();
                      field.current?.focus();
                    }}
                    onClick={() => {
                      menu.update?.run();
                      close();
                    }}
                  >
                    {t("harness.update")}
                  </button>
                </div>
              </>
            )
          )}
        </div>
      </Popover>
      {addingAccount && addAccount && adding && (
        <AddAccountDialog
          add={addAccount}
          family={adding.family}
          harnessName={adding.name}
          {...(accountSignIn ? { signIn: accountSignIn } : {})}
          {...(accountLogIn ? { logIn: () => accountLogIn(adding.harness) } : {})}
          existing={accounts.list?.ids ?? (accounts.list?.accounts ?? []).map((choice) => choice.id)}
          {...(adding.apiKey ? { kinds: ["direct-api-key" as const] } : {})}
          onClose={() => setAddingAccount(false)}
          onAdded={() => {
            setAddingAccount(false);
            onOpenChange(true);
          }}
        />
      )}
    </>
  );
}
