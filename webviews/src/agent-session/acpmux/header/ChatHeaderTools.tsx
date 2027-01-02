// The chat header's top right: quick actions (quickActions.ts decides which show, their order and
// toggle vs open; default Changes while it applies, then Terminal and Browser, which split the pane in
// the chat's folder; Browser always opens a blank browser, the local page is Preview's), the summary
// (Sources) button whose popover also opens the last turn's changes, and the "..." chat menu, which
// starts with the quick actions not shown as buttons. Before them: the branch's pull request with its
// checks (cx-tcwj; PullRequestChip.tsx), when found. Every control renders at final size from the
// first frame; data fills in place.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { sameJson } from "../sameJson";
import { KeyHint } from "../../../ui/KeyHint";
import {
  memo,
  useEffect,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  type ReactNode,
  useContext,
  useLayoutEffect,
} from "react";
import { useT, type StringKey } from "../i18n";
import { Icon } from "../icons/Icon";
import { HeaderIcon } from "./HeaderIcon";
import { useCountedRender } from "../perfRender";
import { useStableProps } from "../stableProps";
import {
  activityCue,
  morphIntoTab,
  motionCues,
  motionMorphs,
  useIconArrivals,
  type HeaderMotionStyle,
} from "./headerMotion";
import { HeaderToolPreview, type HeaderToolPreviewTarget } from "./HeaderToolPreview";
import { PREVIEW_INTENT_DELAY } from "./headerToolPreviewPlacement";
import { motionMode } from "../../../ui/motion/motionMode";
import { menuLetter, type MenuTyping } from "./menuLetters";
import { HEADER_ACTIONS } from "./headerActions";
import { headerQuickTools, type HeaderQuickTool } from "./headerQuickTools";
import { headerRelevance } from "./headerRelevance";
import { HEADER_FOLD_PANEL, useHeaderFold } from "./headerOverflow";
import { nativeChatMenu, nativeCustomizeMenu } from "./nativeMenuBindings";
import { HEADER_SYMBOLS } from "./headerSymbols";
import { useNativeRowTools, type NativeRowToolsHost } from "./useNativeRowTools";
import type { NativeRowNeedsYou, RowToolBinding } from "./nativeRowTools";
import type { NeedsYouItem } from "../needsYou/model";
import { newKinds, type HeaderControls, type NewKind } from "./headerTrio";
import { HeaderNewButton } from "./HeaderNewButton";
import { useShortcut } from "../shortcuts";
import { registerPicker, ChatViewParked } from "../pickerOpeners";
import {
  Menu,
  MenuButton,
  MenuCheckboxItem,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  Submenu,
} from "../../../ui/Menu";
import { ContextMenu, type ContextMenuItem } from "../../../ui/ContextMenu";
import { headerState, useHeaderState } from "./headerState";
import { PullRequestChip } from "./PullRequestChip";
import { NativeRowMenuPopup } from "./NativeRowPopups";
import { nativeFoldedRows } from "./nativeFoldedRows";
import { nativeRowPopupAnchor, useNativeRowPopup, useNativeRowPopupClose } from "./useNativeRowPopup";
import type { NativeRowPopupRequest } from "./nativeRowPopup";
import { TopRightLayouts } from "./TopRightLayouts";
import { usePullRequestOps } from "./pullRequestOps";
import type { PullRequestAction } from "./usePullRequestActions";
import type { MergeResult } from "./PullRequestMerge";
import {
  QUICK_ACTION_DEFAULTS,
  QUICK_ACTION_IDS,
  useQuickActions,
  withMode,
  withMoved,
  withShown,
  type QuickAction,
  type QuickActionId,
  type QuickActionMode,
} from "./quickActions";
import {
  HEADER_GLYPH,
  type ChatMenuItem,
  menuGroups,
  type ChatMenuChild,
  menuKeycap,
  menuItemForShortcut,
} from "./chatHeaderToolsModel";
import { tooltipProps } from "../shortcuts";
import { usePaneView } from "../paneViewStore";
import { experimentArm } from "../../../experiments/experiment";
import { useExperimentSwitch } from "../../../experiments/switches";
import {
  GLASS_CAPSULE_ACTIONS,
  GLASS_TOOLBAR_SWITCH,
  glassToolbarLook,
  SEARCH_CHATS_ACTION,
  type GlassToolbarLook,
} from "./glassToolbar.experiment";

/// Redraws only when what the pane hands it changes. The pane renders on every snapshot and builds
/// the callbacks, native row options, Needs you button and menu inline, so the header re-rendered
/// with nothing changed (bench/delta-renders.bench.ts). Props go through stableProps.ts: callbacks
/// are stable and call the newest one; equal option objects or elements keep identity. Menu rows and
/// the summary button are read during render, so they are read here on each pane render.
/// `chat` names the chat the props are for: on a switch every callback is new, so an open menu runs
/// the chat it opened for (via guardedChatMenu), never the new one.
export function ChatHeaderTools({ chat, ...props }: ChatHeaderToolsProps & { chat?: string }) {
  // A web row whose menu surely has rows reads them only as it opens (ChatMenu's `items`), so the
  // pane's render builds none: chatMenuItems cost ~6.5 ms per attach render, twice. The native row
  // publishes its rows, and a maybe-empty menu is drawn disabled, so those read them every render.
  const lazyMenu = props.menuHasRows === true && props.nativeRowTools?.enabled !== true;
  const stable = useStableProps(
    props,
    lazyMenu ? { summary: [[true], [false]] } : { menu: [[]], summary: [[true], [false]] },
    chat,
  );
  return <ChatHeaderToolsMemo {...stable} />;
}

type ChatHeaderToolsProps = Parameters<typeof ChatHeaderToolsView>[0];

function ChatHeaderToolsView({
  onTerminal,
  onSplitDown,
  onBrowser,
  hasChanges = false,
  onChanges,
  onFiles,
  previewUrl,
  onPreview,
  sideTabs = false,
  onSideTabs,
  onPointerEnter,
  onCustomize,
  tabTools = true,
  summary,
  menu,
  menuHasRows = false,
  onMenuOpen,
  expand,
  onExpanded,
  pullRequestChip,
  onMergePullRequest,
  onPullRequestAction,
  pullRequestScope,
  sessionInfo,
  inbox,
  inboxRelevant = true,
  newButton,
  controls,
  newTab = false,
  nativeRowTools,
  nativeNeedsYou,
  working = false,
  motion,
  glass,
  onSearch,
}: {
  /// Terminal and Browser run their split with the quick action's mode; `toggle` closes the split this
  /// button opened if still there.
  onTerminal: (mode: QuickActionMode) => void;
  /// Split Down runs a terminal split under the chat (Quick Chat's panel has none).
  onSplitDown?: (mode: QuickActionMode) => void;
  onBrowser: (mode: QuickActionMode) => void;
  /// Whether the chat edited files: Changes shows then, and while its diff is open.
  hasChanges?: boolean;
  /// Changes runs the diff viewer with the quick action's mode.
  onChanges?: (mode: QuickActionMode) => void;
  /// Files runs the chat folder's tree with the quick action's mode; absent (remote chat), Files hides.
  onFiles?: (mode: QuickActionMode) => void;
  /// The local page the last turn started or mentioned: Preview shows then, and while its page is open.
  previewUrl?: string;
  /// Preview opens `url` beside the chat; a click that closes it may name none.
  onPreview?: (url: string | undefined, mode: QuickActionMode) => void;
  /// Whether the side panes show: [+] New tab reads Hide tabs in the same spot.
  sideTabs?: boolean;
  onSideTabs?: () => void;
  /// Pointer reached the tools: the App rereads the layout so [+] reads right before a click.
  onPointerEnter?: () => void;
  /// The right-click menu changed the quick actions: the App saves them to `agent-pane/layout.json`.
  onCustomize?: (list: readonly QuickAction[]) => void;
  /// Terminal and Browser split the chat's tab; Quick Chat's panel has none.
  tabTools?: boolean;
  summary: ReactNode | ((native: boolean) => ReactNode);
  /// The menu's rows, read when it opens.
  menu: () => ChatMenuItem[];
  /// The menu has rows whatever the chat's state (chatMenuHasRows): without the native row, the header
  /// reads them only when the menu opens.
  menuHasRows?: boolean;
  /// Runs before the menu opens; the menu shows once it settles.
  onMenuOpen?: () => Promise<unknown>;
  /// A row whose children show open (the palette's Continue In…); `onExpanded` clears it.
  expand?: string;
  onExpanded?: () => void;
  /// The pull request chip (default on); a subagent's pane draws none, the PR being the chat's.
  pullRequestChip?: boolean;
  /// Merge on the PR chip (cx-ncc.77.4): merges that PR; rejects with why not.
  onMergePullRequest?: (pullRequest: { number: number; url: string }) => Promise<MergeResult>;
  onPullRequestAction?: PullRequestAction;
  pullRequestScope?: string;
  /// Session Info's toggle (Debug Settings `agent.sessionInfo`, session-info/SessionInfo.tsx): when set,
  /// the right-side panel toggle replaces the summary, as the first icon.
  sessionInfo?: ReactNode;
  /// The Needs you inbox (needsYou/NeedsYou.tsx), right after the panel toggle so that stays first.
  inbox?: ReactNode;
  /// Whether the inbox has open asks: the three controls draw it only then (headerTrio.ts).
  inboxRelevant?: boolean;
  /// The three controls' New button (headerTrio.ts): which kinds the chat can make now, and making one.
  newButton?: { available: Partial<Record<NewKind, boolean>>; make: (kind: NewKind) => void };
  /// The layout when the gallery picks one; else the App's (`agentChat.headerControls`).
  controls?: HeaderControls;
  /// New Tab keeps the ordinary header row. Consolidated top-right layouts animate their controls
  /// leftward from the trailing ellipsis, which is not the New Tab's normal fade.
  newTab?: boolean;
  /// Only the migrated icons; the host offers this while its native tab row is visible.
  nativeRowTools?: NativeRowToolsHost;
  /// Needs You's native menu data; the web inbox stays the source while native tools are off.
  nativeNeedsYou?: NativeRowNeedsYou;
  /// The chat's turn runs: with a motion style, Changes carries the activity dot (headerMotion.ts).
  working?: boolean;
  /// The motion style when the gallery picks one; else the App's (`agentChat.headerMotion`).
  motion?: HeaderMotionStyle;
  /// The glass toolbar's look when the gallery picks one; else the user's switch
  /// (`experiments.glassToolbarGroups`, off by default) and its arm.
  glass?: GlassToolbarLook | "off";
  /// The glass toolbar's search chip: the command palette's chats page (`agentPane.searchChats`, ⌘K).
  onSearch?: () => void;
}) {
  // Debug measurement (acpmuxPerf): committed header renders (perf.ts `renders`).
  useCountedRender("header");
  const t = useT();
  const terminalKey = useShortcut(HEADER_ACTIONS.terminal);
  const splitDownKey = useShortcut(HEADER_ACTIONS.splitDown);
  const browserKey = useShortcut(HEADER_ACTIONS.browser);
  const changesKey = useShortcut(HEADER_ACTIONS.changes);
  const searchKey = useShortcut(SEARCH_CHATS_ACTION);
  // The glass toolbar (glassToolbar.experiment.ts): only with its switch on or a gallery pick. Keep
  // publishing the native tools so the experiment never moves controls from Swift into the web page.
  const glassSwitch = useExperimentSwitch(GLASS_TOOLBAR_SWITCH);
  const glassLook = glass ?? (glassSwitch ? experimentArm(glassToolbarLook) : "off");
  const { lit, pullRequest, headerControls, headerMotion, headerIcons: iconsPicked, topRightLayout } = useHeaderState();
  const style = motion ?? headerMotion;
  // The glass capsule holds every split action (Split Down and New tab too); the saved list is unchanged.
  const savedActions = useQuickActions();
  const actions =
    glassLook === "off"
      ? savedActions
      : [...GLASS_CAPSULE_ACTIONS].reduce((list, id) => withShown(list, id, true), savedActions);
  const pullRequestOps = usePullRequestOps(pullRequest, onMergePullRequest, onPullRequestAction, pullRequestScope);
  const nativeNeedsYouMenu = nativeNeedsYou?.nativeMenu === true;
  const [needsYouFailure, setNeedsYouFailure] = useState<NativeRowNeedsYou["failure"]>();
  const nativeNeedsYouForTools = nativeNeedsYouMenu
    ? {
        ...nativeNeedsYou,
        failure: needsYouFailure,
        actions: {
          ...nativeNeedsYou.actions,
          answer: async (...args: Parameters<NativeRowNeedsYou["actions"]["answer"]>) => {
            setNeedsYouFailure(undefined);
            return nativeNeedsYou.actions.answer(...args);
          },
          ask: async (...args: Parameters<NativeRowNeedsYou["actions"]["ask"]>) => {
            setNeedsYouFailure(undefined);
            return nativeNeedsYou.actions.ask(...args);
          },
        },
        onFailure: (item: NeedsYouItem, action: "answer" | "ask", error: unknown) =>
          setNeedsYouFailure({
            itemId: item.id,
            action,
            ...(error instanceof Error && error.message ? { reason: error.message } : {}),
          }),
      }
    : undefined;
  // The right-clicked button, read as the menu opens.
  const target = useRef<QuickActionId>(undefined);
  const [menuTarget, setMenuTarget] = useState<QuickActionId>();
  // Quick actions folded into "...": narrow-pane overflow and any conditional tool whose button
  // is hidden from the header bar (never duplicating a visible header button). Built when "..."
  // reads its rows, after the App's tab refresh (onMenuOpen).
  const paneView = usePaneView();
  const live = useRef({
    actions,
    tabTools,
    hasChanges,
    previewUrl,
    onChanges,
    onPreview,
    overflow: [] as HeaderQuickTool[],
    // The folded panel toggle (Session Info or summary), clicked from its "..." row: the hidden button itself.
    panelFolded: false,
  });
  // Declared before "..."'s rows, which read the folded panel toggle from it when the menu opens.
  const toolsRef = useRef<HTMLDivElement>(null);
  const buildFoldedRows = (current: typeof live.current, panel: HTMLElement | null | undefined): ChatMenuItem[] => {
    if (!current.tabTools) return [];
    const panelRow: ChatMenuItem[] = panel
      ? [
          {
            key: "quick-panel",
            label: panel.getAttribute("aria-label") ?? "",
            icon: "view.list.short",
            onSelect: () => panel.click(),
          },
        ]
      : [];
    const { lit } = headerState(paneView);
    const shownIds = new Set<HeaderQuickTool["id"]>();
    for (let i = 0; i < current.actions.length; i += 1) shownIds.add(current.actions[i]!.id);
    // Only buttons truly overflowed out of the header row (or dormant in contextual/trio layouts).
    const folded: ChatMenuItem[] = [
      ...panelRow,
      ...current.overflow.map((tool) => ({
        key: `quick-${tool.id}`,
        label: tool.label,
        icon: tool.icon,
        shortcutAction: (HEADER_ACTIONS as Record<string, string | undefined>)[tool.id],
        disabled: !tool.run,
        onSelect: () => tool.run?.(),
      })),
    ];
    // Changes folds into "..." only when its header button is hidden from quick actions, never duplicating a visible button.
    if (current.onChanges && !shownIds.has("changes") && (current.hasChanges || lit.includes(HEADER_ACTIONS.changes)))
      folded.push({
        key: "quick-changes",
        label: t("header.changes"),
        icon: "diff.file",
        shortcutAction: HEADER_ACTIONS.changes,
        onSelect: () => current.onChanges?.("toggle"),
      });
    // Preview folds whenever it is relevant and not a visible header button.
    if (current.onPreview && !shownIds.has("preview") && (current.previewUrl || lit.includes(HEADER_ACTIONS.preview)))
      folded.push({
        key: "quick-preview",
        label: t("header.preview"),
        icon: "media.play",
        onSelect: () => current.onPreview?.(current.previewUrl, "toggle"),
      });
    return folded;
  };
  const foldedRows = (): ChatMenuItem[] => {
    const current = live.current;
    // The panel toggle folds last, so its row leads "..." above earlier-folded quick actions.
    const panel = current.panelFolded
      ? toolsRef.current?.querySelector<HTMLElement>(".acpmux-header-panel-toggle")
      : null;
    return buildFoldedRows(current, panel);
  };
  const rows = () => menuGroups(foldedRows(), menu());
  const tools = headerQuickTools({
    actions,
    tabTools,
    sideTabs,
    lit,
    hasChanges,
    previewUrl,
    onTerminal,
    onSplitDown,
    onBrowser,
    onChanges,
    onFiles,
    onPreview,
    onSideTabs,
    t,
  });
  // A consolidated layout from Debug Settings (`agentChat.topRight.consolidate`) beats the contextual
  // styles, which apply to the plain row; the three controls and glass toolbar draw their own. The native
  // row never draws one, so it keeps the contextual style.
  const layoutPicked =
    topRightLayout !== "row" &&
    !newTab &&
    nativeRowTools?.enabled !== true &&
    glassLook === "off" &&
    (controls ?? headerControls) !== "trio" &&
    tabTools &&
    actions.length > 0;
  const headerIcons =
    glassLook === "off" && (controls ?? headerControls) !== "trio" && !layoutPicked ? iconsPicked : "standard";
  // Contextual styles draw only icons relevant to the chat now (headerRelevance.ts).
  const relevance = headerRelevance({ style: headerIcons, tools, lit, previewUrl });
  let customize: Map<HeaderQuickTool["id"], ReturnType<typeof nativeCustomizeMenu>> | undefined;
  if (onCustomize) {
    customize = new Map();
    for (let i = 0; i < tools.length; i += 1) {
      const id = tools[i]!.id;
      customize.set(id, nativeCustomizeMenu(customizeItems(actions, id, onCustomize, t, true)));
    }
  }
  // The native row's "..." is built now, so its dormant icons go in first; the web row computes its
  // own overflow below. `standard` keeps today's order.
  const nativeOverflow = headerIcons !== "standard" ? relevance.dormant : [];
  const nativeChatRows =
    nativeRowTools?.enabled === true
      ? menuGroups(
          buildFoldedRows(
            {
              actions,
              tabTools,
              hasChanges,
              previewUrl,
              onChanges,
              onPreview,
              overflow: nativeOverflow,
              panelFolded: false,
            },
            null,
          ),
          menu(),
        )
      : undefined;
  const chatMenu = nativeChatRows && nativeChatMenu(nativeChatRows);
  const nativeSearch: RowToolBinding[] =
    glassLook !== "off" && onSearch
      ? [
          {
            tool: {
              id: SEARCH_CHATS_ACTION,
              symbol: HEADER_SYMBOLS.search,
              label: t("header.searchChats"),
              enabled: true,
              toggled: false,
              glass: true,
            },
            run: onSearch,
          },
        ]
      : [];
  const native = useNativeRowTools(nativeRowTools, relevance.shown, {
    customize,
    glass: glassLook !== "off",
    extra: [
      ...nativeSearch,
      ...(chatMenu
        ? [
            {
              tool: {
                id: "chat-menu",
                symbol: HEADER_SYMBOLS["action.more"]!,
                label: t("chatMenu.open"),
                enabled: chatMenu.items.length > 0,
                toggled: false,
                menu: chatMenu.items,
                glass: glassLook !== "off",
              },
              runMenu: chatMenu.invoke,
              // Reserve the chat menu before the variable check and ask lists spend the budget.
              menuPriority: "fixed" as const,
            },
          ]
        : []),
    ],
    extras: {
      pullRequest: pullRequest && pullRequestChip !== false ? { value: pullRequest, ops: pullRequestOps } : undefined,
      needsYou: nativeNeedsYouForTools,
    },
    t,
  });
  // What a native button opened (RFD 0207: page-owned rows are the page's): the chat menu and the pull request chip are
  // their own React popovers at the button, any other click menu (Needs You) this page's menu of the same rows.
  const nativePopup = useNativeRowPopup();
  const nativePopups =
    native && nativePopup ? (
      nativePopup.id === "chat-menu" ? (
        <ChatMenu
          // The row's buttons folded into "..." lead it, with their own icon and label (nativeFoldedRows.ts).
          items={() => menuGroups(nativeFoldedRows(nativePopup.folded, nativePopup.bindings, tools), rows())}
          onOpen={onMenuOpen}
          anchored={nativePopup}
          registerPickerLabel={null}
        />
      ) : nativePopup.id === "pullRequest" && pullRequest ? (
        <PullRequestChip
          ops={pullRequestOps}
          pullRequest={pullRequest}
          onMerge={onMergePullRequest}
          anchored={nativePopup}
        />
      ) : (
        <NativeRowMenuPopup request={nativePopup} />
      )
    ) : null;
  const shortcuts: Partial<Record<QuickActionId, string | undefined>> = {
    terminal: terminalKey,
    splitDown: splitDownKey,
    browser: browserKey,
    changes: changesKey,
  };
  // The three controls (headerTrio.ts): "...", panel toggle and New, web row only. Quick actions wait
  // in "..."; Terminal, Browser and [+] are New's.
  const trio =
    glassLook === "off" && (controls ?? headerControls) === "trio" && !native && tabTools && newButton !== undefined;
  // A consolidated layout draws its own web controls instead of the row's buttons. The native tab row
  // keeps its tools (nativeRowStaysNative.test.ts); glass toolbar and three controls keep their layout.
  const consolidated =
    topRightLayout !== "row" &&
    !native &&
    glassLook === "off" &&
    (controls ?? headerControls) !== "trio" &&
    tabTools &&
    actions.length > 0
      ? topRightLayout
      : undefined;
  // A pane too narrow for every button folds the trailing ones into "..." instead of cutting them off.
  const webButtons = !native && !trio && tabTools && actions.length > 0;
  // The plain row's own buttons: a consolidated layout draws its set instead.
  const rowButtons = webButtons && !consolidated;
  // Peek draws the rest hidden at the row's leading end, shown on hover; the native row has no hover
  // layer, so they wait in "..." as in `contextual`.
  const peek = headerIcons === "contextualPeek" && !native;
  // Peek's dormant icons take room too: a narrow pane folds them first, then the trailing shown ones.
  const candidates = peek ? [...relevance.shown, ...relevance.dormant] : relevance.shown;
  // Fold order (Leo, 2026-11-29: "its browser icon then terminal icon should gradually just shrink out of view,
  // leaving only the session info, then leaving only hte ellipsis"): trailing quick action first (Browser,
  // then Terminal), then the panel toggle, never "...".
  const hasPanel = !native && (Boolean(sessionInfo) || Boolean(summary));
  const foldOrder = rowButtons
    ? [...candidates.map((tool) => tool.id).reverse(), ...(hasPanel ? [HEADER_FOLD_PANEL] : [])]
    : [];
  const fold = useHeaderFold(toolsRef, foldOrder);
  const quickFold = Math.min(fold, candidates.length);
  const panelFolded = rowButtons && hasPanel && fold > candidates.length;
  const drawn = new Set(rowButtons ? candidates.slice(0, candidates.length - quickFold) : []);
  const folded = rowButtons ? candidates.filter((tool) => !drawn.has(tool)) : [];
  // Dormant icons wait at the top of "..." unless Peek draws them.
  const overflow = trio
    ? tools.filter((tool) => tool.id !== "terminal" && tool.id !== "browser" && tool.id !== "newTab")
    : peek
      ? folded
      : [...relevance.dormant, ...folded];
  useLayoutEffect(() => {
    live.current = {
      actions,
      tabTools,
      hasChanges,
      previewUrl,
      onChanges,
      onPreview,
      overflow,
      panelFolded,
    };
  });
  const chatRowsEmpty =
    nativeRowTools?.enabled === true
      ? nativeChatRows?.length === 0
      : !menuHasRows &&
        !(panelFolded && tabTools) &&
        menuGroups(
          buildFoldedRows(
            { actions, tabTools, hasChanges, previewUrl, onChanges, onPreview, overflow, panelFolded: false },
            null,
          ),
          menu(),
        ).length === 0;
  const shown = relevance.shown.filter((tool) => drawn.has(tool));
  const shownIds = shown.map((tool) => tool.id);
  // Motion styles (headerMotion.ts): the default `still` adds nothing.
  useIconArrivals(toolsRef, style, shownIds);
  const cue = motionCues(style) ? activityCue(shownIds, { working, hasChanges }) : undefined;
  const morphs = motionMorphs(style);
  const [preview, setPreview] = useState<HeaderToolPreviewTarget>();
  const intent = useRef<ReturnType<typeof setTimeout>>(undefined);
  const previewStopVisibility = useRef<(() => void) | null>(null);
  useEffect(
    () => () => {
      clearTimeout(intent.current);
      previewStopVisibility.current?.();
      previewStopVisibility.current = null;
    },
    [],
  );
  const endPreview = () => {
    clearTimeout(intent.current);
    intent.current = undefined;
    previewStopVisibility.current?.();
    previewStopVisibility.current = null;
    setPreview(undefined);
  };
  // With every quick action folded the group is not rendered: an empty group still took a row gap.
  const renderTool = (tool: HeaderQuickTool) => {
    const shortcut = tool.title ? undefined : shortcuts[tool.id];
    // Glass capsule buttons may carry their name and keycap (glassToolbar.experiment.ts arms).
    const inCapsule = glassLook !== "off" && GLASS_CAPSULE_ACTIONS.has(tool.id);
    const keycap = inCapsule && glassLook !== "groups" ? shortcut : undefined;
    return (
      <button
        key={tool.id}
        data-quick-action={tool.id}
        type="button"
        // A single round button and the capsule are `.ui-glass` surfaces drawn by the lens; the capsule's
        // buttons are glyphs on its glass.
        className={glassLook !== "off" && !inCapsule ? "acpmux-header-tool ui-glass" : "acpmux-header-tool"}
        aria-label={tool.label}
        aria-pressed={tool.pressed}
        // The morph's hover preview replaces the tooltip so they never stack.
        {...(morphs ? {} : tooltipProps(tool.title ?? tool.label, shortcut))}
        onPointerEnter={
          morphs
            ? (event) => {
                const doc = event.currentTarget.ownerDocument;
                if (isPageHidden(doc)) return;
                const box = event.currentTarget.getBoundingClientRect();
                clearTimeout(intent.current);
                previewStopVisibility.current?.();
                previewStopVisibility.current = onPageVisibilityChange((hidden) => {
                  if (hidden) endPreview();
                }, doc);
                intent.current = setTimeout(() => {
                  intent.current = undefined;
                  if (isPageHidden(doc)) {
                    endPreview();
                    return;
                  }
                  setPreview({
                    id: tool.id,
                    icon: tool.icon,
                    label: tool.label,
                    title: tool.title,
                    shortcut: shortcuts[tool.id],
                    pressed: tool.pressed,
                    box: { left: box.left, right: box.right, bottom: box.bottom },
                  });
                }, PREVIEW_INTENT_DELAY);
              }
            : undefined
        }
        onPointerLeave={morphs ? endPreview : undefined}
        onClick={(event) => {
          if (morphs) {
            endPreview();
            // Opening (not closing) sends the glyph to where its panel lands.
            if (!tool.pressed && tool.id !== "newTab") morphIntoTab(event.currentTarget, tool.label);
          }
          tool.run?.();
        }}
      >
        <HeaderIcon name={tool.icon} size={HEADER_GLYPH} />
        {inCapsule && glassLook === "labels" && <span className="acpmux-glass-label">{tool.label}</span>}
        {keycap && <KeyHint keys={keycap} className="acpmux-glass-key" aria-hidden="true" />}
      </button>
    );
  };
  const buttons = consolidated ? (
    <TopRightLayouts layout={consolidated} tools={tools} shortcuts={shortcuts} />
  ) : (
    webButtons && shown.length > 0 && shown.map(renderTool)
  );
  // In contextual styles an inbox with no open asks is dormant too.
  const inboxDormant = headerIcons !== "standard" && !inboxRelevant;
  const dormantTools: ReturnType<typeof renderTool>[] = [];
  if (peek) {
    for (let i = 0; i < relevance.dormant.length; i += 1) {
      const tool = relevance.dormant[i]!;
      if (drawn.has(tool)) dormantTools.push(renderTool(tool));
    }
  }
  const dormant =
    peek && (dormantTools.length > 0 || (inboxDormant && inbox)) ? (
      // At the leading end, so resting icons never move when these fade in.
      <div className="acpmux-header-tool-group acpmux-header-dormant" data-header-dormant="">
        {inboxDormant && inbox}
        {dormantTools}
      </div>
    ) : null;
  const chatMenuButton =
    native && glassLook !== "off" ? null : (
      <ChatMenu
        items={rows}
        disabled={chatRowsEmpty}
        onOpen={onMenuOpen}
        nativeOpen={
          native && chatMenu
            ? (row) =>
                nativeRowTools!.callNative("pane.tabRowTools.openMenu", {
                  id: "chat-menu",
                  ...(row ? { menuItemId: row } : {}),
                })
            : undefined
        }
        expand={expand}
        onExpanded={onExpanded}
        triggerClassName={glassLook !== "off" ? "acpmux-header-tool acpmux-header-more ui-glass" : undefined}
      />
    );
  // The glass toolbar: leading singles (panel toggle, summary, Needs You, Changes, Files, Preview) as
  // round glass buttons, split actions in one capsule, "..." round, search chip last. The fold above
  // still applies; header.css drops labels and keycaps first.
  if (glassLook !== "off") {
    const singles = shown.filter((tool) => !GLASS_CAPSULE_ACTIONS.has(tool.id));
    const grouped = shown.filter((tool) => GLASS_CAPSULE_ACTIONS.has(tool.id));
    return (
      <div
        ref={toolsRef}
        className="acpmux-header-tools"
        data-glass-toolbar={glassLook}
        onPointerEnter={onPointerEnter}
      >
        {!native && pullRequest && pullRequestChip !== false && (
          <PullRequestChip ops={pullRequestOps} pullRequest={pullRequest} onMerge={onMergePullRequest} />
        )}
        {!native && sessionInfo}
        {typeof summary === "function" ? summary(native) : !native && summary}
        {(!native || !nativeNeedsYouMenu) && inbox}
        {webButtons && singles.map(renderTool)}
        {webButtons && grouped.length > 0 && (
          <div className="acpmux-header-tool-group acpmux-glass-capsule ui-glass">{grouped.map(renderTool)}</div>
        )}
        {chatMenuButton}
        {nativePopups}
        {!native && onSearch && (
          <button
            type="button"
            className="acpmux-header-tool acpmux-glass-search ui-glass"
            aria-label={t("header.searchChats")}
            {...tooltipProps(t("header.searchChats"), searchKey)}
            onClick={onSearch}
          >
            <HeaderIcon name="search" size={HEADER_GLYPH} />
            {searchKey && <KeyHint keys={searchKey} className="acpmux-glass-key" aria-hidden="true" />}
          </button>
        )}
      </div>
    );
  }
  if (trio)
    return (
      <div ref={toolsRef} className="acpmux-header-tools" data-header-controls="trio" onPointerEnter={onPointerEnter}>
        {pullRequest && pullRequestChip !== false && (
          <PullRequestChip ops={pullRequestOps} pullRequest={pullRequest} onMerge={onMergePullRequest} />
        )}
        {/* Needs You only with open asks: an alert, not a fourth control. */}
        {inboxRelevant && inbox}
        {chatMenuButton}
        {sessionInfo}
        {typeof summary === "function" ? summary(false) : summary}
        <HeaderNewButton kinds={newKinds(newButton.available)} make={newButton.make} />
      </div>
    );
  return (
    <div
      ref={toolsRef}
      className="acpmux-header-tools"
      data-top-right={consolidated}
      onPointerEnter={onPointerEnter}
      data-header-icons={headerIcons === "standard" ? undefined : headerIcons}
      data-header-motion={style === "still" ? undefined : style}
      data-motion-mode={style === "still" ? undefined : motionMode()}
      data-activity={cue?.cue}
      data-activity-on={cue?.on}
      data-header-fold-panel={panelFolded ? "" : undefined}
    >
      {preview && <HeaderToolPreview target={preview} />}
      {nativePopups}
      {dormant}
      {!native && pullRequest && pullRequestChip !== false && (
        <PullRequestChip ops={pullRequestOps} pullRequest={pullRequest} onMerge={onMergePullRequest} />
      )}
      {/* The panel toggle leads the icons, as in Claude and ChatGPT desktop. */}
      {!native && sessionInfo}
      {typeof summary === "function" ? summary(native) : !native && summary}
      {(!native || !nativeNeedsYouMenu) && !inboxDormant && inbox}
      {buttons ? (
        <div className="acpmux-header-tool-group acpmux-header-tool-group-actions">
          {onCustomize ? (
            // Only the buttons: the summary and menu popups are portaled, and right-clicks inside them reach
            // this host through React.
            <ContextMenu
              className="acpmux-header-customize"
              items={customizeItems(actions, menuTarget, onCustomize, t)}
              onOpen={() => setMenuTarget(target.current)}
            >
              <div
                className="acpmux-header-customize"
                onContextMenuCapture={(event) => {
                  const button = (event.target as Element).closest?.("[data-quick-action]");
                  target.current = (button?.getAttribute("data-quick-action") ?? undefined) as
                    | QuickActionId
                    | undefined;
                }}
              >
                {buttons}
              </div>
            </ContextMenu>
          ) : (
            buttons
          )}
        </div>
      ) : null}
      {chatMenuButton}
    </div>
  );
}

/// Quick actions that show whatever the chat holds (Changes and Preview need edits or a page, Files a
/// local folder).
const ALWAYS_SHOWN: ReadonlySet<QuickActionId> = new Set(["terminal", "splitDown", "browser", "newTab"]);

const QUICK_ACTION_NAMES: Record<QuickActionId, StringKey> = {
  terminal: "header.terminal",
  splitDown: "header.splitDown",
  browser: "header.browser",
  changes: "header.changes",
  files: "header.files",
  preview: "header.preview",
  newTab: "header.newTab",
};

/// The header's right-click menu (cx-00n1, Claude Code desktop's toolbar customization): for the
/// clicked button, Move Left/Right and toggle-vs-open ([+] New tab always toggles); then every quick
/// action, checked while shown; then Reset. The last always-shown button cannot be hidden.
function customizeItems(
  list: readonly QuickAction[],
  target: QuickActionId | undefined,
  save: (list: readonly QuickAction[]) => void,
  t: ReturnType<typeof useT>,
  native = false,
): ContextMenuItem[] {
  const items: ContextMenuItem[] = [];
  const index = target ? list.findIndex((action) => action.id === target) : -1;
  const check = (on: boolean, label: string) => (
    <>
      <span className="acpmux-header-customize-check" aria-hidden="true">
        {on ? "✓" : ""}
      </span>
      {label}
    </>
  );
  if (target && index >= 0) {
    const mode = list[index].mode;
    items.push(
      {
        id: "moveLeft",
        label: t("header.quickActions.moveLeft"),
        disabled: index === 0,
        onSelect: () => save(withMoved(list, target, -1)),
      },
      {
        id: "moveRight",
        label: t("header.quickActions.moveRight"),
        disabled: index === list.length - 1,
        onSelect: () => save(withMoved(list, target, 1)),
      },
    );
    if (target !== "newTab") {
      const modes = [
        ["toggle", "header.quickActions.toggles"],
        ["open", "header.quickActions.opens"],
      ] as const;
      for (const [value, key] of modes) {
        items.push({
          id: value,
          label: native ? t(key) : check(mode === value, t(key)),
          ariaLabel: t(key),
          ...(native ? { checked: mode === value } : {}),
          separatorBefore: value === "toggle",
          onSelect: () => save(withMode(list, target, value)),
        });
      }
    }
  }
  for (const id of QUICK_ACTION_IDS) {
    const shown = list.some((action) => action.id === id);
    const name = t(QUICK_ACTION_NAMES[id]);
    items.push({
      id: `show-${id}`,
      label: native ? name : check(shown, name),
      ariaLabel: t(shown ? "header.quickActions.hide" : "header.quickActions.show", { name }),
      ...(native ? { checked: shown } : {}),
      disabled: shown && !withShown(list, id, false).some((action) => ALWAYS_SHOWN.has(action.id)),
      separatorBefore: items.length > 0 && id === QUICK_ACTION_IDS[0],
      onSelect: () => save(withShown(list, id, !shown)),
    });
  }
  items.push({
    id: "reset",
    label: t("header.quickActions.reset"),
    separatorBefore: true,
    disabled: sameJson(list, QUICK_ACTION_DEFAULTS),
    onSelect: () => save(QUICK_ACTION_DEFAULTS),
  });
  return items;
}

export function ChatMenu({
  items,
  disabled,
  onOpen,
  nativeOpen,
  expand,
  onExpanded,
  trigger,
  triggerClassName,
  triggerLabel,
  triggerTitle,
  registerPickerLabel,
  anchored,
}: {
  items: () => ChatMenuItem[];
  /// No rows yet (Quick Chat before its session): the button stays, disabled.
  disabled?: boolean;
  onOpen?: () => Promise<unknown>;
  nativeOpen?: (row?: string) => Promise<unknown>;
  expand?: string;
  onExpanded?: () => void;
  /// Optional trigger content for another header control (ThreadTitle); menu behavior stays shared.
  trigger?: ReactNode;
  triggerClassName?: string;
  triggerLabel?: string;
  triggerTitle?: string;
  /// `null` leaves this menu out of the picker registry (a title menu is not the actions picker).
  registerPickerLabel?: string | null;
  /// Opened by the native row's "..." (nativeRowPopup.ts): drawn at the host button's frame, with no web trigger.
  anchored?: NativeRowPopupRequest;
}) {
  const t = useT();
  const [open, setOpen] = useState(false);
  const [nativeFailed, setNativeFailed] = useState(false);
  const [rows, setRows] = useState<ChatMenuItem[]>([]);
  // Set when the palette asks for one row's children (Continue In…): the menu lists only those.
  const [only, setOnly] = useState<string>();
  const opening = useRef(0);
  const itemsRef = useRef(items);
  useLayoutEffect(() => {
    itemsRef.current = items;
  }, [items]);
  useEffect(
    () => () => {
      opening.current++;
    },
    [],
  );
  const show = (row?: string) => {
    const generation = ++opening.current;
    const apply = () => {
      if (generation !== opening.current) return;
      // `onOpen` may rerender before it settles; read the latest factory after the await so a title menu
      // never commits the previous chat's targets.
      setRows(itemsRef.current());
      setOnly(row);
      setOpen(true);
    };
    if (nativeOpen && !nativeFailed) {
      void nativeOpen(row).catch(() => {
        if (generation !== opening.current) return;
        setNativeFailed(true);
        apply();
      });
      return;
    }
    // Open on the press; refresh native availability in place. A delayed response must never postpone
    // the menu or reopen it after dismissal or unmount.
    apply();
    void onOpen?.()
      .catch(() => undefined)
      .then(apply);
  };
  const showRef = useRef(show);
  useLayoutEffect(() => {
    showRef.current = show;
  });
  useEffect(() => {
    if (!expand) return;
    showRef.current(expand);
    onExpanded?.();
  }, [expand, onExpanded]);
  // Automation and captures open it by label, as a click does (pickerOpeners.ts).
  const label = t("chatMenu.open");
  const parked = useContext(ChatViewParked);
  useEffect(() => {
    const pickerLabel = registerPickerLabel === undefined ? label : registerPickerLabel;
    if (pickerLabel === null || parked) return;
    return registerPicker(pickerLabel, () => showRef.current());
  }, [label, registerPickerLabel, parked]);
  const closeAnchored = useNativeRowPopupClose(anchored);
  // Each press of the native "..." opens it once, with fresh rows, as a press of the web button did.
  const anchoredSeq = anchored?.seq;
  useEffect(() => {
    if (anchoredSeq !== undefined) showRef.current();
  }, [anchoredSeq]);
  const onOpenChange = (next: boolean) => {
    if (next) return show();
    opening.current++;
    setOpen(false);
    if (anchored) closeAnchored();
  };
  const focused = only ? rows.find((row) => row !== "separator" && row.key === only) : undefined;
  const children = focused && focused !== "separator" ? focused.children : undefined;
  // A row's `accelerator` letter (never drawn) picks it, like the title menu's R, F, A, D; ignored when
  // the key is text (menuLetters.ts: field, editor, IME, typeahead).
  const typing = useRef<MenuTyping>({ last: 0 });
  const shortcutRows = children ?? rows;
  const onMenuKeyDown = (event: ReactKeyboardEvent<HTMLDivElement>) => {
    if (event.defaultPrevented || !event.currentTarget.contains(event.target as Node)) return;
    const letter = menuLetter(event, typing.current);
    if (!letter) return;
    const item = menuItemForShortcut(rows, letter) ?? menuItemForShortcut(shortcutRows, letter);
    if (!item || item.disabled || !item.onSelect) return;
    event.preventDefault();
    event.stopPropagation();
    item.onSelect();
    onOpenChange(false);
  };
  const buttonLabel = triggerLabel ?? label;
  if (nativeOpen && !nativeFailed) return null;
  return (
    <Menu open={open} onOpenChange={onOpenChange}>
      {!anchored && (
        <MenuButton
          className={triggerClassName ?? "acpmux-header-tool acpmux-header-more"}
          label={buttonLabel}
          title={triggerTitle}
          disabled={disabled}
        >
          {trigger ?? <HeaderIcon name="action.more" size={HEADER_GLYPH} />}
        </MenuButton>
      )}
      <MenuPopup
        className="acpmux-chat-menu-popover"
        align="end"
        onKeyDown={onMenuKeyDown}
        {...(anchored
          ? { side: "bottom" as const, anchor: nativeRowPopupAnchor(anchored.rect), finalFocus: false }
          : {})}
      >
        {children
          ? childRows(children)
          : rows.map((row, index) =>
              row === "separator" ? (
                // oxlint-disable-next-line react/no-array-index-key
                <MenuSeparator key={`separator-${index}`} />
              ) : row.children ? (
                <Submenu
                  key={row.key}
                  className="acpmux-chat-menu-item"
                  popupClassName="acpmux-chat-menu-popover"
                  disabled={row.disabled}
                  label={
                    <>
                      <Icon name={row.icon} size={14} />
                      <span className="acpmux-chat-menu-label">{row.label}</span>
                    </>
                  }
                >
                  {childRows(row.children)}
                </Submenu>
              ) : (
                <ChatMenuRow key={row.key} item={row} />
              ),
            )}
      </MenuPopup>
    </Menu>
  );
}

function ChatMenuRow({ item }: { item: Exclude<ChatMenuItem, "separator"> }) {
  const registeredShortcut = useShortcut(item.shortcutAction ?? "");
  const shortcut = menuKeycap(registeredShortcut);
  return (
    <MenuItem
      className={item.destructive ? "acpmux-chat-menu-item ui-menu-item-destructive" : "acpmux-chat-menu-item"}
      disabled={item.disabled}
      onSelect={item.onSelect}
    >
      {item.image ? (
        <img className="acpmux-chat-menu-image" src={item.image} alt="" width={14} height={14} />
      ) : (
        <Icon name={item.icon} size={14} />
      )}
      <span className="acpmux-chat-menu-label">{item.label}</span>
      {shortcut && <KeyHint keys={shortcut} className="acpmux-chat-menu-key" />}
    </MenuItem>
  );
}

/// A submenu's rows: each run with `checked` is one radio group (Transcript view's Normal, Thinking,
/// Verbose), others plain, with a line above each `separatorBefore`.
function childRows(children: readonly ChatMenuChild[]): ReactNode[] {
  const nodes: ReactNode[] = [];
  for (let index = 0; index < children.length;) {
    const child = children[index]!;
    if (child.separatorBefore && index > 0) nodes.push(<MenuSeparator key={`separator-${child.key}`} />);
    if (child.on !== undefined) {
      nodes.push(<ChatMenuToggleRow key={child.key} child={child} />);
      index += 1;
      continue;
    }
    if (child.checked === undefined) {
      nodes.push(<ChatMenuChildRow key={child.key} child={child} />);
      index += 1;
      continue;
    }
    const group = [child];
    for (index += 1; index < children.length; index += 1) {
      const next = children[index]!;
      if (next.separatorBefore || next.checked === undefined) break;
      group.push(next);
    }
    nodes.push(<ChatMenuChoice key={`choice-${child.key}`} rows={group} />);
  }
  return nodes;
}

function ChatMenuChoice({ rows }: { rows: readonly ChatMenuChild[] }) {
  const picked = rows.find((row) => row.checked)?.key ?? "";
  return (
    <MenuRadioGroup value={picked} onValueChange={(key) => rows.find((row) => row.key === key)?.onSelect()}>
      {rows.map((row) => (
        <MenuRadioItem
          key={row.key}
          value={row.key}
          className="acpmux-chat-menu-item"
          disabled={row.disabled}
          closeOnClick
        >
          <span className="acpmux-chat-menu-label">{row.label}</span>
        </MenuRadioItem>
      ))}
    </MenuRadioGroup>
  );
}

/// A row that flips on or off; the menu stays open, so the row keeps its own state.
function ChatMenuToggleRow({ child }: { child: ChatMenuChild }) {
  const [on, setOn] = useState(child.on ?? false);
  return (
    <MenuCheckboxItem
      className="acpmux-chat-menu-item"
      disabled={child.disabled}
      checked={on}
      onCheckedChange={() => {
        setOn(!on);
        child.onSelect();
      }}
    >
      <span className="acpmux-chat-menu-label">{child.label}</span>
    </MenuCheckboxItem>
  );
}

function ChatMenuChildRow({ child }: { child: ChatMenuChild }) {
  const registeredShortcut = useShortcut(child.shortcutAction ?? "");
  const shortcut = menuKeycap(registeredShortcut);
  return (
    <MenuItem className="acpmux-chat-menu-item" disabled={child.disabled} onSelect={child.onSelect}>
      <span className="acpmux-chat-menu-label">{child.label}</span>
      {shortcut && <KeyHint keys={shortcut} className="acpmux-chat-menu-key" />}
    </MenuItem>
  );
}

const ChatHeaderToolsMemo = memo(ChatHeaderToolsView);
