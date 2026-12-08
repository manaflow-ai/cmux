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
import React, { useCallback, useContext, useLayoutEffect, useMemo, useReducer, useRef, useState } from "react";
import { Button } from "../../ui/Button";
import { focusRoute } from "../../ui/focusRoute";
import type { ListCommand } from "../../ui/keyStyle";
import { useOpenSide } from "../../ui/openSide";
import { Popover } from "../../ui/Popover";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import { isMousePress } from "../../ui/pressRelease";
import { asPlainKey, useListKeys } from "../../ui/useListKeys";
import { RESIZE_HANDLE_PROPS } from "../../scrollers";
import { AddAccountDialog } from "./AddAccountDialog";
import { useChatAccounts } from "./chatAccounts";
import { SearchIcon } from "./ComposerPickers";
import { modelIdName } from "./defaultChoice";
import { HarnessUpdatesSection } from "./HarnessUpdates";
import { useT } from "./i18n";
import { droppedOrder, orderTabs, setModelPickerOrder, useModelPickerOrder } from "./modelPickerOrder";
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
import { AccountCardCorner, type AccountListHandle, type AddAccountRequest } from "./model-picker/AccountCardPopover";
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

/// The model button's menu: columns where it has a rail, else the list menu.
export function QuickModelColumns(props: QuickSurfaceProps) {
  const { families } = props.menu;
  if (!families) return <QuickModelMenu {...props} />;
  return <ColumnsShell {...props} menu={{ ...props.menu, families }} />;
}

/// Always-mounted outer shell: owns only the trigger chip, focus-return on close, and AddAccountDialog
/// (which stays open after the popover closes). Does zero catalog/layout/observer work while closed.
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
  const appAccounts = useChatAccounts();
  const addAccount = account?.accounts.add ?? appAccounts?.add;
  const accountSignIn = account?.accounts.signIn ?? appAccounts?.signIn;
  const accountLogIn = account?.accounts.logIn ?? appAccounts?.logIn;
  const [adding, setAdding] = useState<{ request: AddAccountRequest; existing: string[] }>();

  return (
    <>
      <Button
        bare
        ref={(node) => {
          const el = node && node.tagName === "BUTTON" ? (node as HTMLButtonElement) : null;
          buttonRef.current = el;
          trigger.current = el;
        }}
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
          chipRef={buttonRef}
          triggerRef={trigger}
          menu={menu}
          accounts={accounts}
          onPendingChange={(hasPending) => {
            hasPendingPickRef.current = hasPending;
          }}
          onFinish={finish}
          onForceClose={() => onOpenChange(false)}
          onOpenAdd={(request, existing) => {
            finish(false, true);
            setAdding({ request, existing });
          }}
        />
      )}

      {adding && addAccount && (
        <AddAccountDialog
          add={addAccount}
          family={adding.request.family}
          harnessName={adding.request.name}
          {...(accountSignIn ? { signIn: accountSignIn } : {})}
          {...(accountLogIn ? { logIn: () => accountLogIn(adding.request.harness) } : {})}
          existing={adding.existing}
          {...(adding.request.apiKey ? { kinds: ["direct-api-key" as const] } : {})}
          onClose={() => setAdding(undefined)}
          onAdded={() => {
            setAdding(undefined);
            onOpenChange(true);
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
  chipRef,
  triggerRef,
  menu,
  accounts,
  onPendingChange,
  onFinish,
  onForceClose,
  onOpenAdd,
}: {
  id: string | undefined;
  side: "top" | "bottom";
  chipRef: React.RefObject<HTMLButtonElement | null>;
  triggerRef: React.RefObject<HTMLButtonElement | null>;
  menu: ColumnsMenu;
  accounts: AccountListHandle;
  onPendingChange(hasPending: boolean): void;
  onFinish(next: boolean, back?: boolean): void;
  onForceClose(): void;
  onOpenAdd(request: AddAccountRequest, existing: string[]): void;
}) {
  const t = useT();
  const { families, current, effort, fast, auth, search, setup } = menu;
  const account = menu.ownModel ? undefined : menu.account;

  const starredText = t("picker.starred");
  const list = useMemo<QuickFamily[]>(
    () =>
      families.list.some((family) => family.starred)
        ? families.list
        : [{ id: STARRED_TAB, name: starredText, starred: true, models: [], more: [] }, ...families.list],
    [families.list, starredText],
  );

  const [state, dispatch] = useReducer(pickerSessionReducer, undefined, () => createInitialSessionState(list, families));

  // Clear optimistic session edit once the session reports its updated effort/fast.
  const [seenSession, setSeenSession] = useState({ effort: effort?.current, fast: fast?.checked });
  if (seenSession.effort !== effort?.current || seenSession.fast !== fast?.checked) {
    setSeenSession({ effort: effort?.current, fast: fast?.checked });
    dispatch({ type: "setSessionEdit", edit: undefined });
  }

  const shown =
    list.find((family) => family.id === state.tab) ??
    list.find((family) => family.id === families.current) ??
    list.find((family) => !family.starred);

  // An external harness switch while open moves the menu to that harness's tab (cmux#55750),
  // unless a pick made on Starred just landed (keep Starred).
  const [seenCurrent, setSeenCurrent] = useState(families.current);
  if (families.current !== seenCurrent) {
    setSeenCurrent(families.current);
    const pickedOnStarred =
      !!state.pendingPick &&
      state.pendingPick.model.family === families.current &&
      !!shown?.starred &&
      !state.query;
    if (families.current) {
      dispatch({
        type: "harnessChanged",
        nextTab: heldTab(families) ?? families.current,
        keepCurrentTab: pickedOnStarred,
      });
    }
  }

  // Keep the outer shell's focus-return check in sync with whether a pick is currently pending.
  useLayoutEffect(() => {
    onPendingChange(state.pendingPick !== undefined);
  }, [state.pendingPick, onPendingChange]);

  const field = useRef<HTMLInputElement | null>(null);
  const fieldRef = useCallback((node: HTMLInputElement | null) => {
    field.current = node;
    if (node && !node.ownerDocument.activeElement?.closest(".acpmux-cols")) {
      focusRoute(node, "person", "model menu opened: focus search field", { preventScroll: true });
    }
  }, []);
  const modelsListRef = useRef<HTMLDivElement | null>(null);
  const [modelsListElement, setModelsListElement] = useState<HTMLDivElement | null>(null);
  const onListElement = useCallback((element: HTMLDivElement | null) => {
    modelsListRef.current = element;
    setModelsListElement(element);
  }, []);
  const updateAction = useRef<HTMLButtonElement | null>(null);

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
    () => (found ? searchGroups(found, list, families.current) : undefined),
    [found, list, families.current],
  );

  // Flat model list for the active tab (order is invariant to selection).
  const rows: QuickModel[] = groups
    ? groups.flatMap((group) => group.rows)
    : shown
      ? [...shown.models, ...shown.more]
      : [];
  const isRunning = (model: QuickModel) => isModelRunning(model, families.current, current);
  if (!state.query && current && shown?.id && shown.id === families.current && rows.length > 0 && !rows.some(isRunning)) {
    rows.unshift({ id: current, name: modelIdName(current, t), family: shown.id });
  }

  const twins = twinRows(groups ?? [{ id: "", name: "", rows }]);
  const runningIndex = rows.findIndex(isRunning);
  const heldFor = families.held;
  const heldIndex = heldFor ? rows.findIndex((model) => isModelHeld(model, heldFor)) : -1;
  const used = families.used;

  const locked = !state.query && !!shown?.locked;
  const firstIndex = locked && rows.length > 0 ? 0 : rows.findIndex((model) => !model.disabled);
  const sessionRow: QuickModel | undefined =
    runningIndex < 0 && families.current && (current || effort || fast) && (!shown || shown.id === families.current)
      ? { id: current ?? "", name: current ? modelIdName(current, t) : "", family: families.current }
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
    });

  const ladder = focus ? levelsOf(focus) : [];
  const layout = usePickerLayout({
    chipRef,
    triggerRef,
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
  const setting = focus ? shownFor(focus) : undefined;
  const picked = setting?.picked;
  const canLandEffort = focusRuns ? !!effort : menu.inlineEffort === true;
  const offers = focus?.offers && focus.offers.length > 1 ? focus.offers : [];
  const runningOffer = picked
    ? focus?.offers?.find((offer) => modelKeyOf(offer) === modelKeyOf(picked))
    : focus?.offers?.find((offer) => offer.id === current && focus.family === families.current);
  const fastShown = focus ? (focusRuns ? !!fast : !!focus.canFast) : false;
  const focusOff = !!focus?.disabled;
  const isChosen = (model: QuickModel) => isModelChosen(model, state.pendingPick, heldFor, families.current, current);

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
          effort: rowHeld?.effort ?? (pendingHere ? pendingModel?.effort : undefined) ?? effort?.current,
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
      if ((lands === undefined || lands === effort?.current) && next.fast === !!fast?.checked) {
        onPendingChange(false);
        dispatch({ type: "setPendingPick", pick: undefined });
        menu.families.onPick(withoutChoice(target));
      } else hold(target, { ...(lands ? { effort: lands } : {}), fast: fastNamed(row, next.fast) });
      return;
    }
    if (same && (runs(target) || (next.picked && modelKeyOf(next.picked) === targetKey))) return;
    if (next.fast && state.fastOffFor === rowKey) dispatch({ type: "setFastOffFor", key: undefined });
    hold(target, { ...(lands ? { effort: lands } : {}), fast: fastNamed(row, next.fast) });
    if (state.fastOffFor === rowKey && !next.fast && target.family === families.current && fast?.checked) {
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
    if (row.kind === "level") return pickLevel(row.choice.id);
    if (row.kind === "offer") return pickOffer(row.offer);
    return toggleFast();
  };

  const showTab = (index: number) => {
    const entry = tabs[index];
    if (!entry) return;
    const family = leadRoute(entry, families.current);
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
    dispatch({ type: "selectTab", tab: leadRoute(entry, families.current).id, col: 0, railKeys: true });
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
    if (event.target !== field.current && event.target !== event.currentTarget && event.target !== modelsListRef.current)
      return;
    const step = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
    const clamp = (n: number, length: number) => Math.max(0, Math.min(length - 1, n));
    if (step) {
      event.preventDefault();
      if (state.col === 0) {
        const at = tabs.findIndex((entry) => entry === shownTab);
        moveTab(clamp(at + step, tabs.length));
      } else if (state.col === 1) {
        if (step > 0 && updateAction.current && (rows.length === 0 || hl === rows.length - 1)) {
          focusRoute(updateAction.current, "person", "arrow down past models: focus update footer");
          updateAction.current.scrollIntoView?.({ block: "nearest" });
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
      if (command !== "list.leave" || !modelsListRef.current) return false;
      dispatch({ type: "setCol", col: 1 });
      focusRoute(modelsListRef.current, "person", "key style list key", { preventScroll: true });
    },
  });
  const keyDown = (event: React.KeyboardEvent<HTMLDivElement>) => {
    if (event.target === field.current) fieldKeys(event);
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
      return void focusRoute(field.current, "person", "key style list key", { preventScroll: true });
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
    (state.query ? byId(families.current) : undefined);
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
      anchor={layout.anchor}
      label={t("picker.model")}
      className="acpmux-cols"
      side={side}
      align={layout.align}
      flip={false}
      popupSettle="own"
      initialFocus={field}
      finalFocus={false}
    >
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; the width also has its default */}
      <div
        className="acpmux-cols-resize"
        {...RESIZE_HANDLE_PROPS}
        data-edge={layout.align === "end" ? "start" : "end"}
        aria-hidden="true"
        onPointerDown={(event) => layout.startResize(event, "width")}
        onDoubleClick={layout.resetWidth}
      />
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; the height also has its default */}
      <div
        className="acpmux-cols-resize-y"
        {...RESIZE_HANDLE_PROPS}
        data-edge={side === "top" ? "top" : "bottom"}
        aria-hidden="true"
        onPointerDown={(event) => layout.startResize(event, "height")}
        onDoubleClick={layout.resetHeight}
      />
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a pointer-only grip; both dimensions also have defaults */}
      <div
        className="acpmux-cols-resize-corner"
        {...RESIZE_HANDLE_PROPS}
        data-edge={layout.align === "end" ? "start" : "end"}
        data-side={side === "top" ? "top" : "bottom"}
        aria-hidden="true"
        onPointerDown={(event) => layout.startResize(event, "both")}
        onDoubleClick={() => {
          layout.resetWidth();
          layout.resetHeight();
        }}
      />
      {/* ui-allow: Up, Down, Left, Right and Return move through the columns, as in a column browser. */}
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- the field's keys bubble here: arrows move the columns */}
      <div
        ref={layout.frameRef}
        className="acpmux-cols-frame"
        onKeyDown={keyDown}
        onPointerDown={(event) => {
          const target = event.target as Element;
          if (state.profileOpen && !target.closest?.(".acpmux-cols-corner, .acpmux-cols-card")) {
            dispatch({ type: "setProfileOpen", open: false });
          }
          if (
            target !== field.current &&
            !target.classList?.contains("acpmux-cols-list") &&
            !target.classList?.contains("acpmux-cols-tune-scroll")
          ) {
            event.preventDefault();
          }
        }}
      >
        <div
          ref={layout.bodyRef}
          className="acpmux-cols-body"
          style={
            layout.natural?.effort
              ? ({ "--acpmux-cols-tune-fit": `${layout.natural.effort}px` } as React.CSSProperties)
              : undefined
          }
          data-tune-fit={layout.natural?.effort}
        >
          <div className="acpmux-cols-search">
            <AccountCardCorner
              profileOpen={state.profileOpen}
              owner={owner}
              ownerTab={ownerTab}
              currentFamily={families.current}
              account={account}
              accounts={accounts}
              signIn={menu.signIn}
              auth={auth}
              onToggleProfile={() => dispatch({ type: "toggleProfile" })}
              onCloseProfile={() => dispatch({ type: "setProfileOpen", open: false })}
              onPickAccount={(routeId) => {
                dispatch({ type: "setProfileOpen", open: false });
                focusRoute(field.current, "person", "an account picked on the card: back to the search field", {
                  preventScroll: true,
                });
                accounts.pick(routeId);
              }}
              onShowRoute={showRoute}
              onOpenAdd={(request) => {
                const existing =
                  accounts.list?.ids ?? (accounts.list?.accounts ?? []).map((choice) => choice.id);
                onOpenAdd(request, existing);
              }}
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
              currentFamily={families.current}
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
              onListElement={onListElement}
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
            currentFamily={families.current}
            onPickLevel={pickLevel}
            onPickOffer={pickOffer}
            onToggleFast={toggleFast}
          />
        </div>
        {menu.updates ? (
          <HarnessUpdatesSection
            updates={menu.updates}
            onOwnUpdate={close}
            firstAction={updateAction}
            onFirstKeyDown={(event) => {
              if (event.key !== "ArrowUp") return;
              event.preventDefault();
              focusRoute(field.current, "person", "arrow up from updates: return to search field", {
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
                  ref={updateAction}
                  type="button"
                  className="acpmux-cols-update-action"
                  onKeyDown={(event) => {
                    if (event.key !== "ArrowUp") return;
                    event.preventDefault();
                    focusRoute(field.current, "person", "arrow up from update button: return to search field", {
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
