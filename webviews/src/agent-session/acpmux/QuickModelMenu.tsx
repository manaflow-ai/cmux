import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { authBlocksSend, authLoginText, authText, canSessionLogin } from "./sessionAuth";
import React, {
  Fragment,
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { AgentMark } from "../shared/AgentMark";
import {
  builtinConnectionIdForFamily,
  defaultAccountLabel,
  useAccountEmails,
  useAccountLabels,
} from "../../pages/shared/accountLabels";
import {
  mergePickerAccounts,
  signInName,
  useChatAccounts,
  type ChatAccountList,
  type MergedPickerAccountGroup,
} from "./chatAccounts";
import { openModelSettings } from "./links";
import { ChatViewParked, registerAccountsOpener, registerAddAccountOpener } from "./pickerOpeners";
import { ClaudeConnectRow } from "./ClaudeConnectRow";
import { isModelRouterKind } from "./routerKinds";
import { SearchIcon } from "./ComposerPickers";
import { carriedEffortForModel, reasoningChoices } from "./composerPickerModel";
import { isDefaultChoice } from "./defaultChoice";
import { EffortTrack } from "./EffortTrack";
import { useComposerSettings } from "./composerSettings";
import { Icon } from "./icons/Icon";
import { useT } from "./i18n";
import { useChatDisplay } from "./chatDisplay";
import { resolveHarnessPlacement } from "../../ui/harnessPlacement";
import { CHAT_COLUMN } from "./modelPickerLayout";
import { HarnessUpdateDismissButton, HarnessUpdatesSection } from "./HarnessUpdates";
import { useOpenSide } from "../../ui/openSide";
import { OnNewTab } from "./newTabComposer";
import { useScrollEdges } from "../../ui/scrollEdges";
import {
  Menu,
  MenuButton,
  MenuCheckboxItem,
  MenuGroup,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  Submenu,
} from "../../ui/Menu";
import {
  type QuickMenu,
  symbolOf,
  initialOf,
  type QuickModel,
  groupKey,
  familyTabs,
  leadRoute,
  otherTabRoutes,
  searchGroups,
  twinRows,
  runsOffers,
  useAccountList,
  heldTab,
  type UsedLook,
} from "./quickModelMenuModel";
import { droppedOrder, orderTabs, setModelPickerOrder, useModelPickerOrder } from "./modelPickerOrder";
import { startRailDrag } from "./railReorder";
/// Model count (tab rows plus More models) at which the `long` look shows its search field.
const LONG_LIST = 8;

/// Keys 1 to 9 pick a tab's first rows; the visible list is not limited.
const FILTER_ROWS = 9;
const EFFORT_SLIDER_KEYS = new Set(["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End"]);

const rowValue = (model: Pick<QuickModel, "family" | "id">) => `${model.family}\u0000${model.id}`;

/// What the composer passes the picker for its compact menu; the picker adds the models.
export type QuickMenuExtras = Pick<
  QuickMenu,
  "effort" | "account" | "signIn" | "auth" | "fast" | "searchField" | "providers" | "searchGroups" | "harnessPlacement"
>;

/// Compact model menu: numbered rows, Effort and Account flyouts, Fast mode. Its search
/// filters in place using the full picker's matching.
export function QuickModelMenu({
  open,
  onOpenChange,
  trigger,
  chip,
  menu,
  onMore,
  children,
}: {
  open: boolean;
  onOpenChange(open: boolean): void;
  /// The chip (menu button); the full picker anchors here.
  trigger: React.RefObject<HTMLButtonElement | null>;
  /// `data-tooltip-shortcut`: Switch Model's keycaps, shown after the title (shortcuts.ts).
  chip: { "data-menu": string; label: string; title: string; "data-tooltip-shortcut"?: string | undefined };
  menu: QuickMenu;
  /// Opens the full picker, searching `query` if typed.
  onMore(query?: string): void;
  /// The chip's face.
  children: React.ReactNode;
}) {
  const t = useT();
  const settings = useComposerSettings();
  const display = useChatDisplay();
  const placement =
    menu.harnessPlacement ??
    resolveHarnessPlacement(display.harnessPlacement, settings.harnessPlacement, display.managedHarnessPlacement);
  // On New Tab the menu opens down, shows no key hints and opens More models in place (newTabComposer.ts).
  const newTab = useContext(OnNewTab);
  // Side is chosen once for the menu's maximum height so shorter tabs stay on the same chip edge; the surface still fits its content.
  const { open: sideOpen, setOpen: setSideOpen, side } = useOpenSide(trigger, newTab ? "bottom" : "top", 320);
  if (sideOpen !== open) setSideOpen(open);
  const { models, current, effort, auth, fast, ownModel } = menu;
  const account = ownModel ? undefined : menu.account;
  const families = menu.families;
  const currentFamily = families?.list.find((family) => family.id === families.current);
  const findModel = (list: readonly Omit<QuickModel, "family">[]): Omit<QuickModel, "family"> | undefined => {
    for (let i = 0; i < list.length; i += 1) {
      const model = list[i]!;
      if (model.id === current) return model;
      const offers = model.offers;
      if (offers) {
        for (let j = 0; j < offers.length; j += 1) {
          if (offers[j]!.id === current) return offers[j]!;
        }
      }
    }
    return undefined;
  };
  const currentModel = currentFamily
    ? (findModel(currentFamily.models) ?? findModel(currentFamily.more))
    : findModel(models);
  // Explicitly unsupported effort overrides session options, including the standalone fallback; an absent capability lets the live session supply choices.
  const levels =
    currentModel?.efforts?.length === 0 ? [] : (effort?.levels.filter((choice) => !isDefaultChoice(choice)) ?? []);
  const level = levels.find((choice) => choice.id === effort?.current);
  // Rail tab and filter reset on each opening.
  const [tab, setTab] = useState(families?.current);
  const [query, setQuery] = useState("");
  // On New Tab, More models is a row showing the tab's other models in place (as T3 Code's menu does), not a submenu: the rail tab it opened on.
  const [moreFor, setMoreFor] = useState<string | undefined>();
  // Fast mode for a tab other than the chat's (Leo 2026-10-31: "Why is there no
  // fast mode for codex"): nothing runs there yet, so the row holds the choice for models picked from that family tab. Off on each open; the chat's own tab keeps the session's option.
  const [heldFast, setHeldFast] = useState<string | undefined>();
  const moreListId = useId();
  // Reset on open, in render: the composer re-renders while open (streaming), and an effect on families would discard the tab and filter.
  const [wasOpen, setWasOpen] = useState(open);
  if (open !== wasOpen) {
    setWasOpen(open);
    if (open) {
      // A held pick of another harness opens on its tab: the menu shows what the next message runs.
      const currentTab = families
        ? familyTabs(families.list).find((tab) => tab.routes.some((route) => route.id === families.current))
        : undefined;
      setTab(
        heldTab(families) ??
          (currentTab ? leadRoute(currentTab, families?.current).id : families?.current) ??
          families?.list.find((family) => !family.starred)?.id,
      );
      setQuery("");
      setMoreFor(undefined);
      setHeldFast(undefined);
    }
  }
  // The chat's harness changing under an open menu moves it to that tab, as the columns menu does (QuickModelColumns.tsx, cmux#55750).
  const [seenCurrent, setSeenCurrent] = useState(families?.current);
  if (families?.current !== seenCurrent) {
    setSeenCurrent(families?.current);
    if (open && families?.current) {
      setTab(heldTab(families) ?? families.current);
      setMoreFor(undefined);
      setHeldFast(undefined);
    }
  }
  // Typing can unmount the focused row (Effort, Account, a filtered-out model); focus moves to the first remaining row so keys still reach the menu. A re-render with the same filter (streaming) keeps the keyboard's row so Enter picks it.
  // With a search field, focus stays in it from open, and a key typed on a row returns to it.
  const popup = useRef<HTMLDivElement | null>(null);
  // A changed tab or filter starts with its first model in view.
  const body = useRef<HTMLDivElement | null>(null);
  const rail = useRef<HTMLFieldSetElement | null>(null);
  const railEdges = useScrollEdges();
  const bodyEdges = useScrollEdges();
  const bodyRef = useCallback(
    (node: HTMLDivElement | null) => {
      body.current = node;
      bodyEdges(node);
    },
    [bodyEdges],
  );
  useLayoutEffect(() => {
    const selected = rail.current?.querySelector<HTMLElement>('[aria-pressed="true"]');
    selected?.scrollIntoView?.({ block: "nearest", inline: "nearest" });
  }, [open, tab]);
  // Compact width never narrows while open: a tab switch keeps width and rail place (#25796) though each tab's rows (Account, Effort only on the chat's tab) differ. The floor is the widest width since opening; the observer goes with the rail.
  const railWidth = useRef<(() => void) | null>(null);
  const holdsWidth = menu.widthLook !== "wide";
  const railRef = useCallback(
    (node: HTMLFieldSetElement | null) => {
      railEdges(node);
      rail.current = node;
      railWidth.current?.();
      railWidth.current = null;
      const popupNode = node?.closest<HTMLElement>(".ui-popup");
      if (!popupNode || !holdsWidth) return;
      const doc = popupNode.ownerDocument;
      let widest = 0;
      let dirtyWhileHidden = false;
      popupNode.style.minWidth = "";
      const updateWidest = (): (() => void) | undefined => {
        if (isPageHidden(doc)) {
          dirtyWhileHidden = true;
          return;
        }
        dirtyWhileHidden = false;
        const width = popupNode.getBoundingClientRect().width;
        if (width <= widest) return;
        widest = width;
        const nextMinWidth = `min(${width}px, var(--available-width, calc(100vw - 24px)))`;
        return () => {
          // Capped by the pane's room (min-width beats max-width), so a narrowing pane or a first reading before the boundary applies stays inside.
          popupNode.style.minWidth = nextMinWidth;
        };
      };
      const stopResize = observeElementResize(popupNode, updateWidest);
      const stopVisibility = onPageVisibilityChange((hidden) => {
        if (hidden || !dirtyWhileHidden) return;
        updateWidest()?.();
      }, doc);
      railWidth.current = () => {
        stopVisibility();
        stopResize();
      };
    },
    [holdsWidth, railEdges],
  );
  const toTop = () => {
    if (body.current) body.current.scrollTop = 0;
  };
  const focusedFor = useRef<string | undefined>(undefined);
  const search = menu.search;
  const field = useRef<HTMLInputElement | null>(null);
  const shown = families?.list.find((family) => family.id === tab);
  const accounts = useAccountList(
    open,
    account,
    shown?.accountFamily ?? currentFamily?.accountFamily ?? account?.family,
  );
  const parked = useContext(ChatViewParked);
  const appAccounts = useChatAccounts();
  const canAddAccount = Boolean(
    (account?.accounts.add ?? appAccounts?.add) &&
    (accounts.list?.family ?? currentFamily?.accountFamily ?? account?.family),
  );
  useEffect(() => {
    if (parked || !canAddAccount) return;
    return registerAddAccountOpener(() => {
      if (trigger.current?.closest("[inert]")) return;
      onOpenChange(false);
      openModelSettings();
    });
  }, [parked, canAddAccount, onOpenChange, trigger]);
  useEffect(() => {
    if (parked) return;
    return registerAccountsOpener(() => {
      if (trigger.current?.closest("[inert]")) return;
      onOpenChange(false);
      openModelSettings();
    });
  }, [parked, onOpenChange, trigger]);
  const look = menu.searchField ?? "always";
  // Models in the list, More models included (an empty query finds every one).
  const listed =
    look !== "long"
      ? 0
      : families
        ? shown
          ? shown.models.length + shown.more.length
          : 0
        : (search?.find("").length ?? 0);
  const showField = !!search && (look === "always" || query !== "" || (look === "long" && listed > LONG_LIST));
  useLayoutEffect(() => {
    const input = field.current;
    const node = input?.closest<HTMLElement>(".ui-popup") ?? popup.current;
    if (!open || !node || !(families || search)) {
      focusedFor.current = undefined;
      return;
    }
    const active = node.ownerDocument.activeElement;
    const typed = query !== focusedFor.current;
    focusedFor.current = query;
    if (input) {
      // Search rows can arrive a render after the text: a row the arrows reached meanwhile is replaced, and focus stays in the list on its first row, not back in the field.
      const row =
        query && !typed && !node.contains(active)
          ? node.querySelector<HTMLElement>('.acpmux-quick-item[role="menuitemradio"]:not([data-disabled])')
          : null;
      if (row) row.focus({ preventScroll: true });
      else if ((query && typed && active !== input) || !node.contains(active)) {
        input.focus({ preventScroll: true });
        input.setSelectionRange(input.value.length, input.value.length);
      }
    } else if ((query && typed) || !node.contains(active)) {
      const first = node.querySelector<HTMLElement>('[role^="menuitem"]:not([data-disabled])');
      (first ?? node).focus({ preventScroll: true });
    }
  }, [query, open, families, search, showField, tab, moreFor]);
  const onChatTab = !families || tab === families.current;
  // Another tab whose models honor Fast mode draws the same Fast row as the chat's tab.
  const tabFast =
    !query &&
    !onChatTab &&
    !shown?.launch &&
    !!shown &&
    !shown.starred &&
    [...shown.models, ...shown.more].some((model) => model.canFast && !model.disabled);
  const inlineMore = newTab && families !== undefined;
  // The symbols layout labels a harness's other models Legacy models with a count, as the reference picker does (Leo 2026-10-30, "like this, but symbols at the top").
  const moreLabel = (count: number) =>
    placement === "symbols" ? (
      <span className="acpmux-quick-label acpmux-quick-legacy">
        <span className="acpmux-menu-label">{t("picker.legacyModels")}</span>
        <span className="acpmux-quick-value">{t("picker.modelCount", { n: count })}</span>
      </span>
    ) : (
      <span className="acpmux-menu-label">{t("picker.moreModels")}</span>
    );
  const moreShown = inlineMore && !query && moreFor !== undefined && moreFor === tab;
  // The list draws search matches, else the tab's top models. With a rail, matches sit under their harness name in rail order (Lawrence, via Leo 2026-10-28: "search feels
  // confusing here in the model picker"); rows keep that order so Enter picks the top one.
  const found = useMemo(() => (query && search ? search.find(query) : undefined), [query, search]);
  const groupLook = menu.searchGroups ?? "harness";
  const groups = useMemo(
    () =>
      found && families && groupLook === "harness" ? searchGroups(found, families.list, families.current) : undefined,
    [found, families, groupLook],
  );
  const rows: QuickModel[] = groups
    ? (() => {
        const out: QuickModel[] = [];
        for (let g = 0; g < groups.length; g += 1) {
          const groupRows = groups[g]!.rows;
          for (let i = 0; i < groupRows.length; i += 1) out.push(groupRows[i]!);
        }
        return out;
      })()
    : (found ?? (!families ? models.map((model) => ({ ...model, family: "" })) : (shown?.models ?? [])));
  // During search the rail keeps only harnesses with matches (all if none, so a harness is a click away).
  const railTabs = useMemo(() => {
    if (!families || !groups?.length) return families?.list ?? [];
    const matched = new Set<string>();
    for (let i = 0; i < groups.length; i += 1) matched.add(groups[i]!.id);
    return families.list.filter((family) => matched.has(groupKey(family)));
  }, [families, groups]);
  // One tab per model family; its routes are Account choices, not tabs.
  // Tab order is the person's (modelPickerOrder.ts): Starred first, then theirs, then the rest.
  const order = useModelPickerOrder();
  const tabs = useMemo(
    () =>
      orderTabs(
        familyTabs(railTabs).map((tab) => ({ ...tab, starred: tab.routes.some((route) => route.starred) })),
        order,
      ),
    [railTabs, order],
  );
  /// A drag dropped tab `key` at `to` among the movable tabs; that is the new order.
  const dropTab = (key: string, to: number) => {
    const movable: string[] = [];
    for (let i = 0; i < tabs.length; i += 1) {
      const entry = tabs[i]!;
      if (!entry.starred) movable.push(entry.key);
    }
    setModelPickerOrder(droppedOrder(order, movable, key, to));
  };
  // The rail runs left to right for symbols or top strip, else top to bottom.
  const railAxis = placement === "symbols" || placement === "top" ? "x" : "y";
  const shownTab = tabs.find((entry) => entry.routes.some((route) => route.id === tab));
  let routes: (typeof tabs)[number]["routes"] = [];
  if (shownTab && !shownTab.routes[0]?.starred) {
    const otherRouteIds = new Set<string>();
    for (const route of otherTabRoutes(shownTab, shown?.id)) otherRouteIds.add(route.id);
    routes = shownTab.routes.filter((route) => route.id === shown?.id || otherRouteIds.has(route.id));
  }
  // Rows in one harness whose name and detail match also show their model id.
  const twins = useMemo(() => twinRows(groups ?? (found ? [{ id: "", name: "", rows: found }] : [])), [groups, found]);
  const providerLook = menu.providers ?? "row";
  // The running model's row when several providers serve it: the Provider row switches among them.
  const runningRow = onChatTab
    ? (families ? shown?.models : models)?.find((model) => runsOffers(model, current))
    : undefined;
  const runningProvider = runningRow?.offers?.find((offer) => offer.id === current)?.provider;
  const valueOf = (model: Pick<QuickModel, "family" | "id">) => (families ? rowValue(model) : model.id);
  const providerRow = (offer: QuickModel & { provider: string }, className = "acpmux-quick-item") => (
    <MenuRadioItem
      key={valueOf(offer)}
      value={valueOf(offer)}
      closeOnClick
      disabled={offer.disabled}
      className={className}
    >
      <span className="acpmux-menu-label">{offer.provider}</span>
      {ranHere(offer) && used && <UsedMark look={used} />}
    </MenuRadioItem>
  );
  // The chat's own running model, where a started chat marks what it ran (UsedMark).
  const used = families?.used;
  const ranHere = (model: Pick<QuickModel, "family" | "id">) =>
    used !== undefined && model.family === families?.current && model.id === current;
  const pickRow = (picked: QuickModel) => {
    if (picked.disabled) return;
    onOpenChange(false);
    // Another tab's model lands with the Fast mode its tab's row holds.
    const withFast =
      heldFast !== undefined &&
      !query &&
      families &&
      // Held per family tab: switching its route in the Account row keeps it.
      shownTab?.key === heldFast &&
      shownTab.routes.some((route) => route.id === picked.family) &&
      picked.family !== families.current &&
      picked.canFast &&
      !picked.fast
        ? { ...picked, fast: true }
        : picked;
    const running = (!families || withFast.family === families.current) && withFast.id === current;
    // Switching to another model carries the chat's thinking level (clamped to the nearest level
    // the new model offers, or its default), matching the columns and list pickers.
    const carried = !running && !withFast.effort ? carriedEffortForModel(effort?.current, withFast) : undefined;
    const row = carried ? { ...withFast, effort: carried } : withFast;
    // With another harness's model held, the running row is a pick again: it drops the hold.
    if (running && !row.effort && !row.fast && !families?.held) return;
    if (query && search) search.pick(row);
    else if (!families && row.effort && menu.onModelEffort) menu.onModelEffort(row.id, row.effort);
    else if (!families) menu.onModel(row.id);
    else families.onPick(row);
  };
  const effortChoices = (model: QuickModel) => {
    const running = (!families || model.family === families.current) && model.id === current;
    // Inline effort is opt-in. Other compact-menu callers may pass a combined callback for the full picker and keep the standalone Effort submenu.
    if (menu.inlineEffort !== true || (!families && !menu.onModelEffort)) return [];
    // The opt-in slider owns the running model's effort control; skip a duplicate segmented control while the Effort row is openable.
    if (running && effort?.slider) return [];
    // An explicit empty list must not inherit session choices, including Ultracode.
    if (model.efforts?.length === 0) return [];
    const advertised = running
      ? levels
      : model.efforts !== undefined
        ? reasoningChoices(
            model.efforts.map((value) => ({ value })),
            {
              efforts: model.efforts,
              ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}),
            },
            t,
          )
        : [];
    // Ultracode is session-specific and may be reported on the harness effort option though the catalog model's list predates it; keep it in the inline row and the Effort submenu.
    const ultracode = effort?.levels.find((choice) => choice.id === "ultracode");
    if (running && ultracode && !advertised.some((choice) => choice.id === "ultracode")) {
      return [...advertised, ultracode];
    }
    return advertised;
  };
  const withEffort = (model: QuickModel, name: React.ReactNode) => {
    const choices = effortChoices(model);
    const stars = families?.stars;
    // A row's star beside its effort column: a plain button, not a menu item, so Up/Down skip it and a click never picks the model. No key: ⌘D is Split Right, and the open menu takes no app shortcut it does not show on a row.
    const starred = stars?.has(model) ?? false;
    const star = stars ? (
      <button
        type="button"
        className="acpmux-quick-star"
        tabIndex={-1}
        aria-pressed={starred}
        aria-label={`${t(starred ? "picker.unstar" : "picker.star")}: ${model.name}`}
        title={t(starred ? "picker.unstar" : "picker.star")}
        onPointerDown={(event) => event.stopPropagation()}
        onClick={(event) => {
          event.stopPropagation();
          stars.toggle(model);
        }}
      >
        <StarIcon filled={starred} />
      </button>
    ) : null;
    if (choices.length === 0)
      return star ? (
        <div className="acpmux-quick-model-effort" key={valueOf(model)}>
          {name}
          {star}
        </div>
      ) : (
        name
      );
    const running = (!families || model.family === families.current) && model.id === current;
    const pickEffort = (value: string) => {
      // The current model is already selected: apply its effort via the reported option so the harness updates the same config as the Effort submenu. A different model uses the combo path, which waits for that model to be reported.
      if (running && effort?.onPick) {
        onOpenChange(false);
        effort.onPick(value);
        // A searched combo may also ask for Fast. It uses the combo path, mapping "fast" to the option's plain tier (the Fast toggle would restore a remembered higher one); effort went through the reported option above, so session-only levels (Ultracode) land.
        if (model.fast) pickRow({ ...model, effort: undefined });
        return;
      }
      pickRow({ ...model, effort: value });
    };
    const look = menu.effortLook ?? "list";
    // A non-running row names the level a pick lands (the model's recommended one), as the running row does, on every tab: a blank column until hover hid that models have effort choices (https://github.com/manaflow-ai/cmux/issues/29915).
    const shown = running
      ? choices.find((choice) => choice.id === effort?.current)
      : choices.find((choice) => choice.recommended);
    const held = !running && !!shown;
    // One-line row: model, then effort item at the trailing edge (running level and chevron). Hover or ArrowRight opens levels as a side dropdown in its own popup (not clipped by the list's scroll, not over the next row); a level lands model and effort together.
    return (
      <div
        className="acpmux-quick-model-effort"
        key={valueOf(model)}
        data-effort-look={look}
        data-running={running ? "" : undefined}
        data-held={held ? "" : undefined}
      >
        {name}
        <Submenu
          className="acpmux-quick-item acpmux-quick-effort-trigger"
          popupClassName="acpmux-quick-menu acpmux-quick-submenu acpmux-quick-effort-menu"
          disabled={model.disabled}
          label={
            <span className="acpmux-quick-effort-now">
              {shown?.name}
              <span className="sr-only">{`${model.name} · ${t("effort.title")}`}</span>
            </span>
          }
        >
          {look === "slider" ? (
            <div className="acpmux-quick-effort-vertical" data-effort-look="slider">
              <EffortTrack
                efforts={choices}
                current={running ? effort?.current : undefined}
                fallback={choices.find((choice) => choice.recommended)?.id}
                sliderStyle={effort?.sliderStyle}
                onPick={pickEffort}
                onRangeKey={(event) => {
                  if (EFFORT_SLIDER_KEYS.has(event.key)) event.stopPropagation();
                }}
                focusOnMount
              />
            </div>
          ) : (
            <MenuRadioGroup value={running ? (effort?.current ?? "") : ""} onValueChange={pickEffort}>
              {choices.map((choice) => (
                <MenuRadioItem
                  key={choice.id}
                  className="acpmux-quick-item acpmux-quick-effort-segment"
                  label={`${model.name} · ${choice.name}`}
                  value={choice.id}
                  closeOnClick
                >
                  {/* One grid cell for the name and its badge, as a model row's label: the check
                      keeps the trailing column and the row stays one line. */}
                  <span className="acpmux-quick-label">
                    <span className="acpmux-menu-label">{choice.name}</span>
                    {look === "list" && choice.recommended && (
                      <span className="acpmux-quick-effort-badge">{t("picker.modeRecommended")}</span>
                    )}
                  </span>
                </MenuRadioItem>
              ))}
            </MenuRadioGroup>
          )}
        </Submenu>
        {star}
      </div>
    );
  };
  /// Editing keys stay in the field: Base UI typeahead and the menu's keys never see them. Digits on an empty field still pick a row; Left/Right move along the rail.
  const fieldKeyDown = (event: React.KeyboardEvent<HTMLInputElement>) => {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    if (event.nativeEvent.isComposing || event.keyCode === 229) {
      event.stopPropagation();
      return;
    }
    const { key } = event;
    // Down lands on the first model row at once, before the menu's keys: otherwise a Down after typing could stay in the field and the next hit the row's effort item, so a keyboard pick from search never reached a model.
    if (key === "ArrowDown" && !event.shiftKey) {
      const first = event.currentTarget
        .closest(".acpmux-quick-menu")
        ?.querySelector<HTMLElement>('.acpmux-quick-item[role="menuitemradio"]:not([data-disabled])');
      if (first) {
        event.preventDefault();
        event.stopPropagation();
        first.focus();
        return;
      }
    }
    if (!query && (/^[1-9]$/.test(key) || key === "ArrowLeft" || key === "ArrowRight")) return;
    if (key.length === 1 || ["Backspace", "Delete", "Home", "End", "ArrowLeft", "ArrowRight"].includes(key))
      event.stopPropagation();
  };
  const accountLabels = useAccountLabels();
  const accountEmails = useAccountEmails();
  const effectiveAccountFamily =
    accounts.list?.family ?? shown?.accountFamily ?? currentFamily?.accountFamily ?? account?.family;
  const builtinId = builtinConnectionIdForFamily(effectiveAccountFamily);
  const builtinMeta = effectiveAccountFamily ? accounts.list?.builtins?.[effectiveAccountFamily] : undefined;
  const customBuiltinLabel = builtinId ? accountLabels[builtinId]?.trim() : undefined;
  const builtinEmail = builtinMeta?.email?.trim() || (builtinId ? accountEmails[builtinId]?.trim() : undefined);
  // No route bound: the sign-in acpmux reports for the chat, else the harness's own login (cmux#63167). Only on the chat's default: a bound route's sign-in is its own, and one picked here isn't reported until the agent restarts.
  const login = t("picker.harnessLogin");
  const defaultSignIn =
    customBuiltinLabel ||
    builtinEmail ||
    (!accounts.list?.active && !accounts.picked && signInName(menu.signIn)) ||
    login;
  const mergedAccountGroups = accounts.list
    ? mergePickerAccounts({
        list: accounts.list,
        scope: effectiveAccountFamily ?? shown?.id,
        accountEmails,
        builtinEmail,
        builtinSignedIn: builtinMeta?.signedIn ?? true,
        includeBuiltin: builtinMeta?.signedIn !== false || !accounts.list.active,
      })
    : [];
  const groupDisplayName = (group: MergedPickerAccountGroup): string => {
    const custom = group.members
      .map((member) =>
        member.kind === "route"
          ? accountLabels[member.account.id]?.trim()
          : builtinId
            ? accountLabels[builtinId]?.trim()
            : undefined,
      )
      .find(Boolean);
    if (custom) return custom;
    const email =
      group.primary.email?.trim() ||
      group.members.map((member) => member.email?.trim()).find(Boolean) ||
      group.email ||
      undefined;
    if (group.primary.kind === "route") {
      return defaultAccountLabel(group.primary.account.id, group.primary.account.name, email);
    }
    return email || defaultSignIn;
  };
  const activeGroup = mergedAccountGroups.find((group) => group.anyActive);
  const activeAccount = activeGroup
    ? activeGroup.primary.kind === "route"
      ? activeGroup.primary.account
      : undefined
    : accounts.list?.accounts.find((choice) => choice.id === accounts.list?.active);
  const accountValue = accounts.switchFailed
    ? t("picker.accountSwitchFailed")
    : accounts.list
      ? activeGroup
        ? groupDisplayName(activeGroup)
        : (activeAccount?.name ?? defaultSignIn)
      : undefined;
  const routeRows = account && (
    <AccountRows
      list={accounts.list}
      groups={mergedAccountGroups}
      labelOf={groupDisplayName}
      defaultName={defaultSignIn}
      failed={accounts.failed}
      switchFailed={accounts.switchFailed}
      grouped={menu.routeLayout !== "inline"}
      // Add account opens Settings > Models, as the columns' account card does (openModelSettings).
      onAdd={
        account.accounts.add && (accounts.list?.family ?? effectiveAccountFamily)
          ? () => {
              onOpenChange(false);
              openModelSettings();
            }
          : undefined
      }
      onPick={(routeId) => {
        onOpenChange(false);
        void accounts.pick(routeId);
      }}
    />
  );
  // Account row: the family's routes if several, and the running route's accounts.
  const chatRouteAccounts = onChatTab && !!account;
  const accountShown = routes.length > 1 || chatRouteAccounts;
  const routeName = routes.length > 1 ? shown?.name : undefined;
  const accountLabel =
    [routeName, chatRouteAccounts ? accountValue : undefined].filter(Boolean).join(" · ") || undefined;
  const familyRoutes =
    routes.length > 1 ? (
      <MenuRadioGroup
        value={tab ?? ""}
        onValueChange={(id) => {
          const route = routes.find((candidate) => candidate.id === id);
          if (!route) return;
          // A route with no models of its own starts its harness, as its tab did.
          if (route.launch && !route.note) {
            onOpenChange(false);
            families?.onLaunch?.(route.id);
            return;
          }
          setTab(route.id);
          toTop();
        }}
      >
        {routes.map((route) => (
          <MenuRadioItem
            key={route.id}
            value={route.id}
            closeOnClick={false}
            className="acpmux-quick-item acpmux-quick-route"
          >
            <span className="acpmux-quick-label">
              <span className="acpmux-menu-label">{route.name}</span>
              {route.note && <span className="acpmux-quick-value">{route.note}</span>}
            </span>
          </MenuRadioItem>
        ))}
      </MenuRadioGroup>
    ) : null;
  const chatAccounts = chatRouteAccounts ? (
    <>
      {familyRoutes && <MenuSeparator />}
      {routeRows}
    </>
  ) : null;
  const keyDown = (event: React.KeyboardEvent<HTMLDivElement>) => {
    // ⌘1 to ⌘9 pick a row like 1 to 9, also during search (where a bare digit is text).
    const commandDigit = event.metaKey && !event.ctrlKey && !event.altKey && /^[1-9]$/.test(event.key);
    if (
      (event.metaKey && !commandDigit) ||
      event.ctrlKey ||
      event.altKey ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229
    )
      return;
    // Only the menu's own keys, not a submenu's (React bubbles those through the portal).
    if (!event.currentTarget.contains(event.target as Node)) return;
    popup.current = event.currentTarget;
    // Left/Right move along the rail (tabs aren't rows, so Up/Down stay in the list); in the search field only while empty (fieldKeyDown).
    if (families && !query && (event.key === "ArrowLeft" || event.key === "ArrowRight")) {
      const stops = tabs;
      const add = rail.current?.querySelector<HTMLButtonElement>(".acpmux-quick-rail-add");
      const fromAdd = event.target === add;
      const count = stops.length + (add ? 1 : 0);
      if (!count) return;
      const at = fromAdd ? stops.length : stops.findIndex((entry) => entry === shownTab);
      const index = (at + (event.key === "ArrowRight" ? 1 : -1) + count) % count;
      event.preventDefault();
      if (index === stops.length) add?.focus();
      else {
        setTab(leadRoute(stops[index]!, families.current).id);
        if (fromAdd) {
          const button =
            rail.current?.querySelectorAll<HTMLButtonElement>(".acpmux-quick-rail-tab")[tabs.indexOf(stops[index]!)];
          (field.current ?? button)?.focus();
        }
        toTop();
      }
      return;
    }
    if (
      event.target === rail.current?.querySelector(".acpmux-quick-rail-add") &&
      (event.key === "Enter" || event.key === " ")
    )
      return;
    // While filtering a digit is name text ("gpt 5"); Enter picks the highlighted match.
    const filters = !!(families || search);
    if (/^[1-9]$/.test(event.key) && (commandDigit || !(filters && query))) {
      const choice = rows[Number(event.key) - 1];
      if (!choice) return;
      event.preventDefault();
      pickRow(choice);
    } else if (event.target === field.current) {
      // The field edits its own text (fieldKeyDown). Enter picks the highlighted row (pointer's or arrows'), else the first match.
      if (event.key !== "Enter") return;
      if (!query && shown?.launch && !shown.note) {
        event.preventDefault();
        onOpenChange(false);
        families?.onLaunch?.(shown.id);
        return;
      }
      const highlighted = event.currentTarget.querySelector<HTMLElement>('[role^="menuitem"][data-highlighted]');
      if (highlighted) {
        event.preventDefault();
        highlighted.click();
      } else if (query && rows[0]) {
        event.preventDefault();
        pickRow(rows[0]);
      }
    } else if (filters && event.key === "Backspace" && query) {
      event.preventDefault();
      setQuery(query.slice(0, -1));
      toTop();
    } else if (event.key.length === 1 && (/\S/.test(event.key) || (filters && query))) {
      event.preventDefault();
      // Typing filters in place, Claude Code style; without a rail it searches the full picker.
      if (filters) {
        setQuery(query + event.key);
        toTop();
      } else {
        onOpenChange(false);
        onMore(event.key);
      }
    }
  };
  // The checked row is what the next message runs: a held other-harness pick, else the chat's model.
  const currentValue = families
    ? families.held
      ? rowValue({ family: families.held.family, id: families.held.id ?? "" })
      : rowValue({ family: families.current ?? "", id: current ?? "" })
    : (current ?? "");
  // Keep the normal state a compact list. A typed query stays labelled; the static "Model · this session" caption is omitted as redundant with the trigger.
  const modelRows = (
    <>
      {rows.length === 0 && (query || (!shown?.cloudSoon && (families || !authBlocksSend(auth?.verdict)))) ? (
        <MenuItem disabled className="acpmux-quick-item acpmux-quick-note">
          {query
            ? t(families ? "picker.noMatchesFor" : "picker.noMatchesForQuery", { query })
            : shown?.setUp
              ? t("harnesses.notInstalledNamed", { agent: shownTab?.name ?? shown.name })
              : (shown?.note ?? (ownModel ? t("picker.chiefOwnModel") : t("picker.noModels")))}
        </MenuItem>
      ) : (
        // A harness not installed says why its models can't start, with its Install row, above the models where the eye lands first.
        !query &&
        shown?.note &&
        shown.setUp && (
          <MenuItem disabled className="acpmux-quick-item acpmux-quick-note">
            {t("harnesses.notInstalledNamed", { agent: shownTab?.name ?? shown.name })}
          </MenuItem>
        )
      )}
      {!query && shown?.logIn && (
        <MenuItem
          className="acpmux-quick-item"
          {...(shown.logInKeepsOpen ? { closeOnClick: false } : {})}
          onSelect={() => shown.logIn?.()}
        >
          <span className="acpmux-menu-label">{shown.logInLabel ?? t("harness.logIn")}</span>
        </MenuItem>
      )}
      {!query && shown?.cloudSoon && (
        <MenuItem disabled className="acpmux-quick-item acpmux-quick-note" data-cloud-coming-soon="">
          {t("picker.cloud.comingSoon")}
        </MenuItem>
      )}
      {!query && shown?.note && shown.setUp && (
        <MenuItem
          className="acpmux-quick-item"
          closeOnClick={!shown.setUpInPlace}
          disabled={shown.setUpInPlace && shown.setup?.busy}
          onSelect={() => shown.setUp?.()}
        >
          <span className="acpmux-menu-label">{shown.setUpLabel ?? t("harnesses.install")}</span>
        </MenuItem>
      )}
      <MenuRadioGroup
        value={currentValue}
        onValueChange={(value) => {
          let row: QuickModel | undefined;
          for (let i = 0; i < rows.length; i += 1) {
            const choice = rows[i]!;
            if (valueOf(choice) === value) {
              row = choice;
              break;
            }
            const offers = choice.offers;
            if (offers) {
              for (let j = 0; j < offers.length; j += 1) {
                const offer = offers[j]!;
                if (valueOf(offer) === value) {
                  row = offer;
                  break;
                }
              }
              if (row) break;
            }
          }
          if (row) pickRow(row);
        }}
      >
        {(groups ?? [{ id: "", name: "", rows }]).map((group, groupIndex) => {
          const before = groups ? groups.slice(0, groupIndex).reduce((sum, prior) => sum + prior.rows.length, 0) : 0;
          const items = group.rows.map((choice, offset) => {
            const index = before + offset;
            const value = valueOf(choice);
            // The provider the row lands, at the trailing edge; a searched row with no harness heading also names its harness.
            const providerDetail = choice.hint ?? choice.provider;
            const detail =
              [groups ? undefined : choice.harness, providerDetail].filter(Boolean).join(" · ") || undefined;
            const twin = twins.has(choice);
            // The running model (or the one whose provider runs) of a started chat: "used here".
            const ran =
              ranHere(choice) || (ranHere({ family: choice.family, id: current ?? "" }) && runsOffers(choice, current));
            const label = (
              <>
                {twin ? (
                  <span className="acpmux-quick-twin">
                    <span className="acpmux-menu-label">{choice.name}</span>
                    <span className="acpmux-quick-id">{choice.id}</span>
                  </span>
                ) : (
                  <span className="acpmux-menu-label">{choice.name}</span>
                )}
                {choice.tag && <span className="acpmux-quick-tag">{choice.tag}</span>}
                {ran && used && <UsedMark look={used} />}
              </>
            );
            // A searched row names itself whole on hover: model, harness, provider and id.
            const fullName = query
              ? [choice.name, choice.harness, choice.hint ?? choice.provider, choice.id].filter(Boolean).join(" · ")
              : newTab
                ? detail
                  ? `${choice.name} · ${detail}`
                  : choice.name
                : undefined;
            if (choice.offers && providerLook === "submenu")
              return (
                <Submenu
                  key={value}
                  className="acpmux-quick-item acpmux-quick-sub"
                  popupClassName="acpmux-quick-menu acpmux-quick-submenu"
                  label={
                    <>
                      {label}
                      {detail && <span className="acpmux-quick-value">{detail}</span>}
                    </>
                  }
                >
                  <MenuRadioGroup
                    value={currentValue}
                    onValueChange={(next) => {
                      const offer = choice.offers?.find((candidate) => valueOf(candidate) === next);
                      if (offer) pickRow(offer);
                    }}
                  >
                    {choice.offers.map((offer) => providerRow(offer))}
                  </MenuRadioGroup>
                </Submenu>
              );
            if (choice.offers && providerLook === "expanded")
              return (
                <Fragment key={value}>
                  <MenuItem disabled className="acpmux-quick-item acpmux-quick-model-head">
                    <span className="acpmux-quick-label">{label}</span>
                  </MenuItem>
                  {choice.offers.map((offer) => providerRow(offer, "acpmux-quick-item acpmux-quick-offer"))}
                </Fragment>
              );
            return withEffort(
              choice,
              <MenuRadioItem
                key={value}
                value={value}
                closeOnClick
                disabled={choice.disabled}
                className={`acpmux-quick-item${query ? " acpmux-quick-found" : ""}`}
                // tooltip-allow: New Tab's menu keeps its width so long names end in "…"; the tooltip gives the whole name (searched rows add harness, provider, id).
                {...(fullName ? { title: fullName } : {})}
                shortcut={
                  !newTab && !query && index < FILTER_ROWS && value !== currentValue
                    ? `${placement === "symbols" ? "⌘" : ""}${index + 1}`
                    : undefined
                }
              >
                <span className="acpmux-quick-label">
                  {label}
                  {detail && <span className="acpmux-quick-value">{detail}</span>}
                </span>
              </MenuRadioItem>,
            );
          });
          return groups ? (
            <MenuGroup key={group.id} label={group.name}>
              {items}
            </MenuGroup>
          ) : (
            <Fragment key="rows">{items}</Fragment>
          );
        })}
      </MenuRadioGroup>
    </>
  );
  const list = (
    <>
      {query && !groups ? (
        <MenuGroup label={`“${query}”`}>{modelRows}</MenuGroup>
      ) : query ? (
        modelRows
      ) : (
        <>
          {shown?.connect && (
            // The Claude section's Connect row (ClaudeConnectRow.tsx): the whole row opens the dialog.
            <MenuItem
              className="acpmux-quick-item acpmux-quick-connect"
              disabled={shown.connect.connected}
              onSelect={() => shown.connect?.onConnect()}
            >
              <ClaudeConnectRow
                name={shown.name}
                {...(shown.mark ? { mark: shown.mark } : {})}
                connected={shown.connect.connected}
              />
            </MenuItem>
          )}
          {modelRows}
          {inlineMore && shown && shown.more.length > 0 && (
            <MenuItem
              className="acpmux-quick-item acpmux-quick-sub acpmux-quick-disclosure"
              closeOnClick={false}
              expanded={moreShown}
              {...(moreShown ? { controls: moreListId } : {})}
              onSelect={() => setMoreFor(moreShown ? undefined : tab)}
            >
              {moreLabel(shown.more.length)}
              <span className="ui-submenu-chevron" aria-hidden="true" />
            </MenuItem>
          )}
          {/* Its own short scroll area, so Effort, Account and Fast mode stay in view under it. */}
          {moreShown && shown && (
            <fieldset
              id={moreListId}
              className="acpmux-quick-more-list"
              aria-label={t("picker.moreModels")}
              data-single={shown.more.length === 1 ? "" : undefined}
            >
              <MenuRadioGroup
                value={currentValue}
                onValueChange={(value) => {
                  const row = shown.more.find((choice) => rowValue(choice) === value);
                  if (row) pickRow(row);
                }}
              >
                {shown.more.map((choice) =>
                  withEffort(
                    choice,
                    <MenuRadioItem
                      key={choice.id}
                      value={rowValue(choice)}
                      closeOnClick
                      disabled={choice.disabled}
                      className="acpmux-quick-item"
                      // tooltip-allow: a long model name ends in "…" at the menu's width; the tooltip names it whole.
                      title={choice.provider ? `${choice.name} · ${choice.provider}` : choice.name}
                    >
                      <QuickModelLabel model={choice} used={ranHere(choice) ? used : undefined} />
                    </MenuRadioItem>,
                  ),
                )}
              </MenuRadioGroup>
            </fieldset>
          )}
        </>
      )}
      {!query &&
        onChatTab &&
        effort &&
        levels.length > 1 &&
        (effort.slider ||
          !rows.some(
            (row) =>
              row.id === current &&
              effortChoices(row).length > 0 &&
              // Provider submenus and expanded provider rows bypass withEffort; keep the standalone Effort row unless the row visibly has segments.
              (!row.offers || providerLook === "row"),
          )) && (
          <>
            <MenuSeparator />
            <Submenu
              className="acpmux-quick-item acpmux-quick-sub"
              popupClassName="acpmux-quick-menu acpmux-quick-submenu"
              label={<QuickRowLabel label={t("effort.title")} value={level?.name} />}
            >
              {effort.slider ? (
                <div className="acpmux-quick-effort-slider">
                  <EffortTrack
                    efforts={levels}
                    current={effort.current}
                    fallback={levels.find((choice) => choice.recommended)?.id}
                    sliderStyle={effort.sliderStyle}
                    onPick={effort.onPick}
                    onRangeKey={(event) => {
                      if (EFFORT_SLIDER_KEYS.has(event.key)) event.stopPropagation();
                    }}
                    focusOnMount
                  />
                </div>
              ) : (
                <MenuRadioGroup value={effort.current ?? ""} onValueChange={(value) => effort.onPick(value)}>
                  {levels.map((choice) => (
                    <MenuRadioItem key={choice.id} value={choice.id} closeOnClick className="acpmux-quick-item">
                      <span className="acpmux-menu-label">{choice.name}</span>
                    </MenuRadioItem>
                  ))}
                </MenuRadioGroup>
              )}
            </Submenu>
          </>
        )}
      {!query && runningRow?.offers && providerLook === "row" && !(effort && levels.length > 1) && <MenuSeparator />}
      {!query && runningRow?.offers && providerLook === "row" && (
        <Submenu
          className="acpmux-quick-item acpmux-quick-sub"
          popupClassName="acpmux-quick-menu acpmux-quick-submenu"
          label={<QuickRowLabel label={t("picker.provider")} value={runningProvider} />}
        >
          <MenuRadioGroup
            value={currentValue}
            onValueChange={(next) => {
              const offer = runningRow.offers?.find((candidate) => valueOf(candidate) === next);
              if (offer) pickRow(offer);
            }}
          >
            {runningRow.offers.map((offer) => providerRow(offer))}
          </MenuRadioGroup>
        </Submenu>
      )}
      {!query && (!inlineMore || accountShown) && <MenuSeparator />}
      {!query && !ownModel && !inlineMore && families && (shown?.more.length ?? 0) > 0 && (
        <Submenu
          align="start"
          className="acpmux-quick-item acpmux-quick-sub"
          popupClassName="acpmux-quick-menu acpmux-quick-submenu acpmux-quick-more"
          label={moreLabel(shown?.more.length ?? 0)}
        >
          {shown && shown.more.length > 0 && (
            <>
              <MenuRadioGroup
                value={currentValue}
                onValueChange={(value) => {
                  const row = shown.more.find((choice) => rowValue(choice) === value);
                  if (row) pickRow(row);
                }}
              >
                {shown.more.map((choice) =>
                  withEffort(
                    choice,
                    <MenuRadioItem
                      key={choice.id}
                      value={rowValue(choice)}
                      closeOnClick
                      disabled={choice.disabled}
                      className="acpmux-quick-item"
                    >
                      <QuickModelLabel model={choice} used={ranHere(choice) ? used : undefined} />
                    </MenuRadioItem>,
                  ),
                )}
              </MenuRadioGroup>
            </>
          )}
        </Submenu>
      )}
      {!query && !families && !ownModel && (
        <MenuItem className="acpmux-quick-item acpmux-quick-sub" onSelect={() => onMore()}>
          <span className="acpmux-menu-label">{t("picker.moreModels")}</span>
          <span className="ui-submenu-chevron" aria-hidden="true" />
        </MenuItem>
      )}
      {auth && authText(auth.verdict, t) && (
        <>
          <MenuSeparator />
          <MenuItem disabled className="acpmux-quick-item acpmux-quick-note">
            <span className="acpmux-menu-label">{authText(auth.verdict, t)}</span>
          </MenuItem>
          {canSessionLogin(auth.verdict) && auth.onLogin && (
            <MenuItem className="acpmux-quick-item" onSelect={() => auth.onLogin?.()}>
              <span className="acpmux-menu-label">{authLoginText(auth.verdict, t)}</span>
            </MenuItem>
          )}
          {auth.onRefresh && (
            <MenuItem className="acpmux-quick-item" onSelect={() => auth.onRefresh?.()}>
              <span className="acpmux-menu-label">{t("harnesses.checkAgain")}</span>
            </MenuItem>
          )}
        </>
      )}
      {!query &&
        accountShown &&
        (menu.routeLayout === "inline" ? (
          <MenuGroup label={t("picker.account")}>
            {familyRoutes}
            {chatAccounts}
          </MenuGroup>
        ) : (
          // The composer's account switcher (Leo, 2026-10-29: "Why did you remove the
          // account switcher?"; 2026-10-31: "Where is the accounts"); #27151 renamed it Provider. Lists the family's routes (transports, logins, launch setups), then the running route's accounts.
          <Submenu
            className="acpmux-quick-item acpmux-quick-sub acpmux-quick-account"
            popupClassName="acpmux-quick-menu acpmux-quick-submenu"
            label={<QuickRowLabel label={t("picker.account")} value={accountLabel} />}
          >
            {familyRoutes}
            {chatAccounts}
          </Submenu>
        ))}
      {((!query && onChatTab && fast) || tabFast) && (
        <>
          <MenuSeparator />
          <MenuCheckboxItem
            className="acpmux-quick-item acpmux-quick-fast"
            checked={tabFast ? heldFast !== undefined && heldFast === shownTab?.key : !!fast?.checked}
            onCheckedChange={(on) => (tabFast ? setHeldFast(on ? shownTab?.key : undefined) : fast?.onChange(on))}
          >
            <span className="acpmux-menu-label">{t("picker.fastMode")}</span>
            <span className="acpmux-quick-fast-toggle" aria-hidden="true">
              <span />
            </span>
          </MenuCheckboxItem>
        </>
      )}
    </>
  );
  // Keeps the compact surface's width stable across harness tabs. The hidden zero-height probe's widest model plus inline effort segments still counts in the popup's max-content measure, so a tab change doesn't move the rail or push segments past the narrow chat boundary.
  const widthProbe = families ? (
    <div className="acpmux-quick-width-probe" aria-hidden="true">
      {((menu.widthLook ?? "fit") !== "fit" || !shownTab ? families.list : shownTab.routes)
        // The rows a tab shows, never its Legacy models: the longest model name of any harness's
        // Legacy list sized the whole menu, so every row's keys sat far from its name.
        .flatMap((family) => (menu.widthLook === "wide" ? [...family.models, ...family.more] : family.models))
        .map((model) => (
          <div className="acpmux-quick-width-probe-row" key={`${model.family}\u0000${model.id}`}>
            <span className="acpmux-menu-label">{model.name}</span>
            {/* The effort column: its fixed width (CSS), never the levels side by side. */}
            {menu.inlineEffort === true && <span className="acpmux-quick-width-probe-efforts" />}
            {/* The star and the ⌘N key after it, so every tab's rows fit whichever tab shows. */}
            <span
              className={`acpmux-quick-width-probe-trail${families.stars ? " acpmux-quick-width-probe-starred" : ""}`}
            />
          </div>
        ))}
    </div>
  ) : null;
  return (
    <>
      <Menu open={open} onOpenChange={onOpenChange}>
        <MenuButton className="acpmux-picker-button" aria-haspopup="menu" buttonRef={trigger} {...chip}>
          {children}
        </MenuButton>
        <MenuPopup
          // The columns menu sizes itself (QuickModelColumns). The compact menu uses the shared rule; its rail hold (railRef) only raises the same floor, so they never disagree.
          popupSettle={families ? "own" : undefined}
          scroll={families === undefined}
          footer={
            menu.updates ? (
              <HarnessUpdatesSection updates={menu.updates} onOwnUpdate={() => onOpenChange(false)} />
            ) : (
              menu.update && (
                <div className="acpmux-quick-update">
                  <span>{menu.update.text}</span>
                  {menu.update.skip && <HarnessUpdateDismissButton onDismiss={menu.update.skip} />}
                  <MenuItem
                    className="acpmux-quick-update-action"
                    onSelect={() => {
                      menu.update?.run();
                      onOpenChange(false);
                    }}
                  >
                    {t("harness.update")}
                  </MenuItem>
                </div>
              )
            )
          }
          side={side}
          flip={false}
          align="start"
          label={t("picker.model")}
          className={`acpmux-quick-menu acpmux-quick-placement-${placement} acpmux-quick-width-${menu.widthLook ?? "fit"}${families ? " acpmux-quick-railed" : ""}${newTab ? " acpmux-quick-newtab" : ""}`}
          boundary={CHAT_COLUMN}
          // A native menu panel can't draw the harness strip or More models scroll area; keep this surface inside the window both ways.
          escapes={!families}
          // The fallback list (no columns) resizes as the columns do (cmux#51745).
          resize={{ id: "composer.modelList" }}
          // ui-allow: 1 to 9 pick a row in place and typing filters the list, as in Claude Code's model menu.
          onKeyDown={keyDown}
        >
          {widthProbe}
          {showField && (
            <div className="acpmux-quick-search">
              <SearchIcon size={12} />
              <input
                ref={field}
                type="search"
                aria-label={t("picker.search")}
                placeholder={t("picker.search")}
                autoComplete="off"
                spellCheck={false}
                value={query}
                onChange={(event) => {
                  setQuery(event.target.value);
                  toTop();
                }}
                onKeyDown={fieldKeyDown}
              />
            </div>
          )}
          {families ? (
            <div className="acpmux-quick-layout">
              {/* One harness strip at the chip-facing edge: its position stays put as rows change. */}
              <fieldset
                ref={railRef}
                className="acpmux-quick-rail ui-scroll-edge-fade"
                aria-label={t("picker.harness")}
              >
                {tabs.map((entry) => {
                  const family = entry === shownTab ? shown! : leadRoute(entry, families.current);
                  const name = entry.name;
                  // A started chat's own tab draws the "used here" mark (UsedMark).
                  const ownTab = !!used && entry.routes.some((route) => route.id === families.current);
                  return (
                    <button
                      key={entry.key}
                      type="button"
                      aria-label={name}
                      // During search no tab is the list's: matches span every harness.
                      aria-pressed={!query && entry === shownTab}
                      data-used={ownTab ? used : undefined}
                      // The rail tab draws only the harness's mark (symbol, else name initial), never a machine or session initial; its name and title give the harness and whether this chat ran it.
                      // tooltip-allow: the rail tab shows only the harness's mark.
                      title={[name, family.note, ownTab ? t("picker.usedHere") : undefined].filter(Boolean).join(" · ")}
                      className={`acpmux-quick-rail-tab${family.note && family.logInLabel ? " opacity-50" : ""}`}
                      // ui-allow: the rail isn't a menu row; ArrowLeft/Right move along it so Up/Down stay in the list.
                      tabIndex={-1}
                      // Every harness tab moves along the rail; Starred stays first (railReorder.ts).
                      data-tab-key={entry.key}
                      data-movable={entry.starred ? undefined : ""}
                      onPointerDown={entry.starred ? undefined : (event) => startRailDrag(event, railAxis, dropTab)}
                      onClick={() => {
                        if (entry.routes.length === 1 && family.launch && !family.note) {
                          onOpenChange(false);
                          families.onLaunch?.(family.id);
                          return;
                        }
                        setTab(family.id);
                        setQuery("");
                        toTop();
                      }}
                    >
                      {family.starred ? (
                        <StarIcon />
                      ) : symbolOf({ mark: entry.mark ?? family.mark }) ? (
                        <AgentMark agent={entry.mark ?? family.mark} size={16} />
                      ) : placement === "symbols" ? (
                        <span className="acpmux-quick-rail-initial" aria-hidden="true">
                          {initialOf(name)}
                        </span>
                      ) : null}
                      {/* The symbols row is marks only, never text on a tab (Leo 2026-10-31: "NOBODY
                      asked for the harnesses to have labeled text on them
                      THAT'S THE POINT"): the name is the tab's accessible name and its tooltip. */}
                      <span className={`acpmux-quick-harness-name${placement === "symbols" ? " sr-only" : ""}`}>
                        {name}
                      </span>
                      {ownTab && used !== "glyph" && <UsedMark look={used} />}
                    </button>
                  );
                })}
                {families.onAddHarness && (
                  <button
                    type="button"
                    className="acpmux-quick-rail-tab acpmux-quick-rail-add"
                    tabIndex={-1}
                    aria-label={t("modelPicker.addHarness")}
                    title={t("modelPicker.addHarness")}
                    onClick={() => {
                      onOpenChange(false);
                      families.onAddHarness?.();
                    }}
                  >
                    <span aria-hidden="true" className="acpmux-quick-rail-add-icon">
                      +
                    </span>
                    <span className="sr-only">{t("modelPicker.addHarness")}</span>
                  </button>
                )}
              </fieldset>
              <div className="acpmux-quick-body ui-scroll-edge-fade" ref={bodyRef}>
                <div className="acpmux-quick-list">{list}</div>
              </div>
            </div>
          ) : (
            list
          )}
        </MenuPopup>
      </Menu>
    </>
  );
}

/// The rail's Starred tab: an outline star.
export function StarIcon({ filled = false }: { filled?: boolean }) {
  return (
    <svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
      <path
        d="M8 1.8l1.9 3.9 4.3.6-3.1 3 .7 4.3L8 11.6l-3.8 2 .7-4.3-3.1-3 4.3-.6z"
        fill={filled ? "currentColor" : "none"}
        stroke="currentColor"
        strokeWidth="1.2"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/// What a started chat ran (Leo 2026-11-06: "you can have, like, I don't know what other symbol we
/// want to depict, like, oh okay, you previously had this model, this model family, this model
/// provider"): a quiet secondary-ink mark on the chat's own model row, provider row and rail tab, shown only while another harness's model is held (ModelPicker), so it never sits beside the check.
/// `glyph` (undo glyph, `action.undo`) ships: "switch back here"; the clock read as "recent" or "scheduled" (2026-12-05), a dot as unread/status; tooltip "In this chat". A rail tab draws it as a hairline ring (modelPicker.css).
export function UsedMark({ look }: { look: UsedLook }) {
  const t = useT();
  const text = t("picker.usedHere");
  if (look === "caption") return <span className="acpmux-used-caption">{text}</span>;
  return (
    <span className={`acpmux-used-mark acpmux-used-${look}`} title={text}>
      {look === "glyph" && <Icon name="action.undo" size={12} />}
      <span className="sr-only">{text}</span>
    </span>
  );
}

/// Submenu row: name, then current value in secondary text before the chevron. More models row: name, tag, and trailing provider.
function QuickModelLabel({ model, used }: { model: Pick<QuickModel, "name" | "tag" | "provider">; used?: UsedLook }) {
  return (
    <span className="acpmux-quick-label">
      <span className="acpmux-menu-label">{model.name}</span>
      {model.tag && <span className="acpmux-quick-tag">{model.tag}</span>}
      {used && <UsedMark look={used} />}
      {model.provider && <span className="acpmux-quick-value">{model.provider}</span>}
    </span>
  );
}

function QuickRowLabel({ label, value }: { label: string; value?: string }) {
  return (
    <>
      <span className="acpmux-menu-label">{label}</span>
      {value && <span className="acpmux-quick-value">{value}</span>}
    </>
  );
}

/// Account submenu: the harness's own login (the chat's default binding), then each route for a direct account serving this chat, plus its current binding if a transport or older kindless route. A chat bound by workspace or family checks that route and disables CLI login, since unbinding would leave it there. With no routes it lists CLI login alone, with no route-file note (Leo 2026-10-28: "add accounts as route files in whatever.
/// I feel like that's just weird"); a switch acpmux refused says so first.
function AccountRows({
  list,
  groups,
  labelOf,
  failed,
  switchFailed,
  onPick,
  grouped = false,
  onAdd,
  defaultName,
}: {
  list?: ChatAccountList;
  groups: readonly MergedPickerAccountGroup[];
  labelOf(group: MergedPickerAccountGroup): string;
  defaultName?: string;
  failed: boolean;
  switchFailed: boolean;
  onPick(routeId: string | null): void;
  grouped?: boolean;
  onAdd?(): void;
}) {
  const t = useT();
  const refused = switchFailed && (
    <MenuItem disabled className="acpmux-quick-item acpmux-quick-note">
      {t("picker.accountSwitchFailed")}
    </MenuItem>
  );
  if (!list)
    return (
      <>
        {refused}
        <MenuItem disabled>{failed ? t("picker.accountFailed") : "…"}</MenuItem>
      </>
    );
  const workspaceOrGlobal = (list.scope === "workspace" || list.scope === "global") && !!list.active;
  const pickMemberOf = (group: MergedPickerAccountGroup) =>
    workspaceOrGlobal && group.primary.routeId === null
      ? (group.members.find((member) => member.routeId !== null && member.signedIn && member.enabled) ?? group.primary)
      : group.primary;
  const activeGroup = groups.find((group) => group.anyActive);
  // "" is the harness login: follow the default binding, or none.
  const value = activeGroup ? (pickMemberOf(activeGroup).routeId ?? "") : (list.active ?? "");
  const isRouterGroup = (group: MergedPickerAccountGroup) =>
    group.primary.kind === "route" && isModelRouterKind(group.primary.account.kind);
  const groupRow = (group: MergedPickerAccountGroup) => {
    const member = pickMemberOf(group);
    const itemValue = member.routeId ?? "";
    const disabled = workspaceOrGlobal && member.routeId === null;
    const key = group.email
      ? `email:${group.email}`
      : member.kind === "builtin"
        ? "builtin"
        : `route:${member.routeId}`;
    return (
      <MenuRadioItem key={key} value={itemValue} closeOnClick disabled={disabled} className="acpmux-quick-item">
        <span className="acpmux-menu-label">{labelOf(group)}</span>
      </MenuRadioItem>
    );
  };
  const nonRouters = groups.filter((group) => !isRouterGroup(group));
  const routers = groups.filter(isRouterGroup);
  const hasAnyGroup = groups.length > 0;
  return (
    <>
      {refused}
      <MenuRadioGroup value={value} onValueChange={(next) => next !== value && onPick(next || null)}>
        {!hasAnyGroup ? (
          <MenuRadioItem value="" closeOnClick className="acpmux-quick-item" disabled={workspaceOrGlobal}>
            <span className="acpmux-menu-label">{defaultName ?? t("picker.harnessLogin")}</span>
          </MenuRadioItem>
        ) : grouped ? (
          <>
            {nonRouters.map(groupRow)}
            {routers.length > 0 && <MenuGroup label={t("picker.provider")}>{routers.map(groupRow)}</MenuGroup>}
          </>
        ) : (
          groups.map(groupRow)
        )}
      </MenuRadioGroup>
      {onAdd && (
        <MenuItem className="acpmux-quick-item" onSelect={onAdd}>
          {t("picker.addAccount")}
        </MenuItem>
      )}
    </>
  );
}
