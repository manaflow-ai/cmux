"use client";

import { useTranslations } from "next-intl";
import type { PointerEvent as ReactPointerEvent } from "react";
import { BrowserPane } from "./browser-pane";
import { GitHubMark, HarnessTabIcon, TerminalGlyph, XMark } from "./brand-marks";
import { ChatPane } from "./chat-pane";
import { Globe, Plus, SquarePlus } from "./icons";
import type {
  BrowserTabKind,
  ModelOption,
  PermissionMode,
  ProviderId,
  ReasoningLevel,
} from "./interactive-data";
import { navigateBrowserTab, stepBrowserHistory } from "./browser-nav";
import { NewTabPane } from "./new-tab-pane";
import { HeaderMenuButton, HeaderPopoverButton, SessionTaskList, type SessionTask } from "./pane-menus";
import { TryInCmuxCard } from "./try-in-cmux";
import type { DropPreviewFrames, DropZone, LayoutNode, NormalizedRect, PaneLeaf, PaneTab } from "./pane-tree";
import { TerminalPane } from "./terminal-pane";
import type { RailDragState } from "./use-pane-drag";

export type DragHoverTarget = {
  paneId: string;
  zone: DropZone;
  insertIndex?: number;
};

export type PaneRenderCallbacks = {
  project: string;
  machine: string;
  selectedModel: ModelOption;
  reasoning: ReasoningLevel;
  fastMode: boolean;
  permissionMode: PermissionMode;
  modelPickerPaneId: string | null;
  /** The demo tour is playing (or paused mid-chapter). */
  tourPlaying: boolean;
  tourNewTabInput: string | null;
  tourOmnibarOpen: boolean;
  tourOmnibarInput: string | null;
  tourProvider: ProviderId | null;
  draggingTabId: string | null;
  railDrag: RailDragState | null;
  focusedPaneId: string | null;
  /** The pane drawing the white attention ring of an unread notification. */
  attentionPaneId: string | null;
  totalPanes: number;
  onFocusPane: (paneId: string) => void;
  onSelectTab: (paneId: string, tabId: string) => void;
  onAddNewTab: (paneId: string) => void;
  onCloseTab: (paneId: string, tabId: string) => void;
  onTabPointerDown: (
    e: ReactPointerEvent<HTMLDivElement>,
    paneId: string,
    tab: PaneTab,
  ) => void;
  onDividerPointerDown: (
    e: ReactPointerEvent<HTMLDivElement>,
    splitId: string,
    axis: "horizontal" | "vertical",
  ) => void;
  projectIndex: number;
  machineIndex: number;
  onSelectProject: (index: number) => void;
  onSelectMachine: (index: number) => void;
  onNeedsApp: (paneId: string) => void;
  onSelectPermission: (mode: PermissionMode) => void;
  onToggleModelPicker: (paneId: string) => void;
  onCloseModelPicker: () => void;
  onSelectModel: (m: ModelOption) => void;
  onSelectReasoning: (r: ReasoningLevel) => void;
  onToggleFast: () => void;
  onSendChatMessage: (paneId: string, tabId: string, text: string) => void;
  onResolvePermission: (
    paneId: string,
    tabId: string,
    messageId: string,
    decision: "allowed" | "denied",
  ) => void;
  onCompleteWorking: (paneId: string, tabId: string, messageId: string, elapsedSec: number) => void;
  onNewTabSubmit: (paneId: string, tabId: string, text: string) => void;
  onSplitFromChat: (paneId: string, kind: "terminal" | "browser") => void;
  /** ⋯ menu: split this pane right or down with a New Tab. */
  onSplitPane: (paneId: string, direction: "right" | "bottom") => void;
  onNewBrowserTab: (paneId: string) => void;
  /** Change one tab in place (browser navigation). */
  onUpdateTab: (paneId: string, tabId: string, update: (tab: PaneTab) => PaneTab) => void;
  /** A visitor's own prompt: the pane shows a Download card instead of a fake reply. */
  tryPrompt: { paneId: string; text: string } | null;
  onDismissTryPrompt: () => void;
};

/** The tab's icon, centered in cmux NEXT's 16.5 pt favicon box. */
export function TabLeadingIcon({ tab }: { tab: PaneTab }) {
  return (
    <span className="cm-tab-icbox">
      <TabGlyph tab={tab} />
    </span>
  );
}

function TabGlyph({ tab }: { tab: PaneTab }) {
  if (tab.kind === "chat") {
    return (
      <HarnessTabIcon
        provider={tab.agentProvider}
        size={12}
        className="cm-tab-ic cm-tab-spark"
      />
    );
  }
  if (tab.kind === "terminal") {
    return <TerminalGlyph size={13} className="cm-tab-ic" />;
  }
  if (tab.kind === "newtab") {
    return <SquarePlus size={13} strokeWidth={1.7} className="cm-tab-ic" />;
  }
  if (tab.browserUrl) {
    return <Globe size={12} strokeWidth={1.8} className="cm-tab-ic" />;
  }
  if (tab.browserTab === "github-pr" || tab.browserTab === "localhost") {
    return <GitHubMark size={13} className="cm-tab-ic" />;
  }
  if (tab.browserTab === "x-home") {
    return <XMark size={11} className="cm-tab-ic" />;
  }
  return <Globe size={12} strokeWidth={1.8} className="cm-tab-ic" />;
}

function rectStyle(rect: NormalizedRect, belowTabbar = false) {
  const topOffset = belowTabbar ? 45 : 3;
  const heightInset = belowTabbar ? 48 : 6;
  return {
    left: `calc(${(rect.x * 100).toFixed(4)}% + 3px)`,
    top: `calc(${(rect.y * 100).toFixed(4)}% + ${topOffset}px)`,
    width: `calc(${(rect.w * 100).toFixed(4)}% - 6px)`,
    height: `calc(${(rect.h * 100).toFixed(4)}% - ${heightInset}px)`,
  };
}

/**
 * Workspace-level final-layout drop preview (cmux NEXT OutlineRenderer):
 * outlines the exact post-drop frame of the incoming pane plus every pane
 * that resizes or moves when the dragged tab lands.
 */
export function WorkspaceDropOverlay({ preview }: { preview: DropPreviewFrames | null }) {
  if (!preview) return null;
  return (
    <div className="cm-drop-layer" aria-hidden="true">
      {preview.companions.map((c) => (
        <div key={c.id} className="cm-drop-companion" style={rectStyle(c.rect)} />
      ))}
      <div
        className="cm-drop-ring"
        style={rectStyle(preview.target, preview.targetBelowTabbar)}
      />
    </div>
  );
}

function TasksGlyph() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
      <path d="M2.5 4.5h1.5M6.5 4.5h7M2.5 8h1.5M6.5 8h7M2.5 11.5h1.5M6.5 11.5h7" strokeLinecap="round" />
    </svg>
  );
}

function MoreGlyph() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
      <circle cx="3.5" cy="8" r="1.15" />
      <circle cx="8" cy="8" r="1.15" />
      <circle cx="12.5" cy="8" r="1.15" />
    </svg>
  );
}

/** The chat's plan as Session tasks lists it: done, then the step it is on. */
function sessionTasks(tab: PaneTab): SessionTask[] {
  const working = (tab.messages ?? []).some((m) => Boolean(m.working));
  return [
    { id: "read", label: "Read the code the request touches", state: "done" },
    { id: "change", label: "Make the change", state: working ? "active" : "done" },
    { id: "verify", label: "Run the tests and report back", state: working ? "todo" : "done" },
  ];
}

function getTabPresentation(
  tabId: string,
  isActive: boolean,
  isRailHost: boolean,
  rail: RailDragState | null,
  draggingTabId: string | null,
): { tabClass: string; isSelfRailDrag: boolean; shiftPx: number; hasShift: boolean } {
  const isSelfRailDrag = isRailHost && rail?.tab.id === tabId;
  const isDetachedDrag = !rail && draggingTabId === tabId;
  const siblingDx = isRailHost && !isSelfRailDrag ? (rail?.siblingOffsets[tabId] ?? 0) : 0;
  const shiftPx = isSelfRailDrag ? (rail?.dragOffsetX ?? 0) : siblingDx;
  const classes = ["cm-tab"];
  if (isActive || isSelfRailDrag) classes.push("on");
  if (isSelfRailDrag) classes.push("is-rail-dragging");
  else if (isRailHost) classes.push("is-rail-sibling");
  if (isDetachedDrag) classes.push("dragging");
  return {
    tabClass: classes.join(" "),
    isSelfRailDrag,
    shiftPx,
    hasShift: isSelfRailDrag || siblingDx !== 0,
  };
}

function PaneTabItem({
  paneId,
  tab,
  isActive,
  canClose,
  isRailHost,
  rail,
  cb,
}: {
  paneId: string;
  tab: PaneTab;
  isActive: boolean;
  canClose: boolean;
  isRailHost: boolean;
  rail: RailDragState | null;
  cb: PaneRenderCallbacks;
}) {
  const { tabClass, isSelfRailDrag, shiftPx, hasShift } = getTabPresentation(
    tab.id,
    isActive,
    isRailHost,
    rail,
    cb.draggingTabId,
  );

  return (
    <div
      role="tab"
      tabIndex={0}
      aria-selected={isActive}
      title="Drag tab to reorder, move into another tab bar, or split pane"
      data-tour={`tab-${tab.kind}`}
      data-tab-id={tab.id}
      className={tabClass}
      style={hasShift ? { transform: `translate3d(${shiftPx}px, 0, 0)` } : undefined}
      onPointerDown={(e) => cb.onTabPointerDown(e, paneId, tab)}
      onClick={() => cb.onSelectTab(paneId, tab.id)}
      onKeyDown={(e) => {
        if (e.key === "Enter" || e.key === " ") {
          e.preventDefault();
          cb.onSelectTab(paneId, tab.id);
        }
      }}
    >
      <TabLeadingIcon tab={tab} />
      <span className="cm-tab-title">{tab.title}</span>
      {canClose && (
        <button
          type="button"
          className={`cm-tab-close${isSelfRailDrag ? " is-hidden" : ""}`}
          aria-label={`Close ${tab.title}`}
          onPointerDown={(e) => e.stopPropagation()}
          onClick={(e) => {
            e.stopPropagation();
            cb.onCloseTab(paneId, tab.id);
          }}
        >
          <svg width="9" height="9" viewBox="0 0 9 9" aria-hidden="true">
            <path
              d="M1.5 1.5l6 6M7.5 1.5l-6 6"
              stroke="currentColor"
              strokeWidth="1.3"
              strokeLinecap="round"
            />
          </svg>
        </button>
      )}
    </div>
  );
}

function PaneTabStrip({
  pane,
  activeTab,
  canClose,
  cb,
}: {
  pane: PaneLeaf;
  activeTab: PaneTab;
  canClose: boolean;
  cb: PaneRenderCallbacks;
}) {
  const rail = cb.railDrag;
  const isRailHost = rail?.targetPaneId === pane.id;
  const isAdoptedHere = Boolean(isRailHost && rail && rail.sourcePaneId !== pane.id);
  const transferredOut = Boolean(rail && rail.sourcePaneId === pane.id && rail.targetPaneId !== pane.id);
  const visibleTabs = transferredOut ? pane.tabs.filter((t) => t.id !== rail?.tab.id) : pane.tabs;

  return (
    <div className={`cm-tabbar${isRailHost ? " is-rail-host" : ""}`}>
      {visibleTabs.map((tab) => (
        <PaneTabItem
          key={tab.id}
          paneId={pane.id}
          tab={tab}
          isActive={tab.id === activeTab.id}
          canClose={canClose}
          isRailHost={isRailHost}
          rail={rail}
          cb={cb}
        />
      ))}

      {isAdoptedHere && rail && (
        <div
          className="cm-tab on is-rail-dragging is-rail-adopted"
          data-tour="tab-rail-adopted"
          style={{
            width: rail.tabWidth,
            transform: `translate3d(${rail.railLeft}px, 0, 0)`,
          }}
          aria-hidden="true"
        >
          <TabLeadingIcon tab={rail.tab} />
          <span className="cm-tab-title">{rail.tab.title}</span>
        </div>
      )}

      <button
        type="button"
        className={`cm-tab-plus${isRailHost ? " is-hidden" : ""}`}
        data-tour="pane-plus"
        title="New tab (⌘T)"
        aria-label="New tab in pane"
        onClick={() => cb.onAddNewTab(pane.id)}
      >
        <Plus size={18} strokeWidth={2} />
      </button>

      {activeTab.kind === "chat" && (
        <div className="cm-tabbar-actions">
          <HeaderPopoverButton label="Session tasks" icon={<TasksGlyph />}>
            <SessionTaskList tasks={sessionTasks(activeTab)} />
          </HeaderPopoverButton>
          <button
            type="button"
            className={`cm-subbar-btn${cb.totalPanes > 1 ? " lit" : ""}`}
            title="Split Ghostty terminal"
            aria-label="Split Ghostty terminal"
            onClick={() => cb.onSplitFromChat(pane.id, "terminal")}
          >
            <TerminalGlyph size={12} />
          </button>
          <button
            type="button"
            className={`cm-subbar-btn${cb.totalPanes > 1 ? " lit" : ""}`}
            title="Split Chromium browser"
            aria-label="Split Chromium browser"
            onClick={() => cb.onSplitFromChat(pane.id, "browser")}
          >
            <Globe size={13} strokeWidth={1.6} />
          </button>
          <HeaderMenuButton
            label="More actions"
            icon={<MoreGlyph />}
            items={[
              { id: "new-tab", label: "New Tab", shortcut: "⌘T", onSelect: () => cb.onAddNewTab(pane.id) },
              { id: "browser", label: "New Browser Tab", onSelect: () => cb.onNewBrowserTab(pane.id) },
              { id: "right", label: "Split Right", shortcut: "⌘D", onSelect: () => cb.onSplitPane(pane.id, "right") },
              { id: "down", label: "Split Down", shortcut: "⇧⌘D", onSelect: () => cb.onSplitPane(pane.id, "bottom") },
              {
                id: "close",
                label: "Close Tab",
                shortcut: "⌘W",
                disabled: !canClose,
                onSelect: () => cb.onCloseTab(pane.id, activeTab.id),
              },
            ]}
          />
        </div>
      )}
    </div>
  );
}

const PANE_KIND_CLASS: Record<PaneTab["kind"], string> = {
  chat: "cm-chat-pane",
  browser: "cm-browser-pane",
  terminal: "cm-term-pane",
  newtab: "cm-newtab-pane",
};

/** A browser tab whose toolbar works: type an address, Back, Forward. */
function BrowserTabView({ paneId, tab, cb }: { paneId: string; tab: PaneTab; cb: PaneRenderCallbacks }) {
  const update = (fn: (t: PaneTab) => PaneTab) => cb.onUpdateTab(paneId, tab.id, fn);
  return (
    <BrowserPane
      embedded
      activeTab={(tab.browserTab ?? "github-pr") as BrowserTabKind}
      onSelectTab={() => {}}
      onOpenNewTab={() => cb.onAddNewTab(paneId)}
      nav={{
        unknownUrl: tab.browserUrl,
        canGoBack: (tab.browserBack?.length ?? 0) > 0,
        canGoForward: (tab.browserForward?.length ?? 0) > 0,
        onNavigate: (input) => update((t) => navigateBrowserTab(t, input)),
        onBack: () => update((t) => stepBrowserHistory(t, "back")),
        onForward: () => update((t) => stepBrowserHistory(t, "forward")),
      }}
    />
  );
}

/** The Download card over this pane's composer after a visitor's own prompt. */
function PaneTryCard({
  paneId,
  cb,
  newTab,
}: {
  paneId: string;
  cb: PaneRenderCallbacks;
  /** New Tab centers its composer, so the card sits at the pane's foot. */
  newTab: boolean;
}) {
  const t = useTranslations("next.tryInCmux");
  if (cb.tryPrompt?.paneId !== paneId) return null;
  return (
    <TryInCmuxCard
      placement={newTab ? "pane-bottom" : "above-composer"}
      detail={t("agent")}
      onDismiss={cb.onDismissTryPrompt}
    />
  );
}

function PaneLeafView({ pane, cb }: { pane: PaneLeaf; cb: PaneRenderCallbacks }) {
  const activeTab = pane.tabs.find((t) => t.id === pane.activeTabId) ?? pane.tabs[0];
  const canClose = cb.totalPanes > 1 || pane.tabs.length > 1;
  const isFocused = cb.focusedPaneId === null || cb.focusedPaneId === pane.id;

  return (
    <section
      className={`cm-pane ${PANE_KIND_CLASS[activeTab.kind]}${cb.attentionPaneId === pane.id ? " has-attention" : ""}`}
      data-pane-id={pane.id}
      aria-label={`${activeTab.title} pane`}
      onPointerDown={() => cb.onFocusPane(pane.id)}
    >
      <PaneTabStrip pane={pane} activeTab={activeTab} canClose={canClose} cb={cb} />

      {/* Active tab body */}
      <div className="cm-pane-body">
        {activeTab.kind === "chat" && (
          <ChatPane
            embedded
            tabTitle={activeTab.title}
            messages={activeTab.messages ?? []}
            selectedModel={cb.selectedModel}
            reasoning={cb.reasoning}
            fastMode={cb.fastMode}
            permissionMode={cb.permissionMode}
            modelPickerOpen={cb.modelPickerPaneId === pane.id}
            showRightSplit={cb.totalPanes > 1}
            onToggleModelPicker={() => cb.onToggleModelPicker(pane.id)}
            onCloseModelPicker={cb.onCloseModelPicker}
            onSelectModel={cb.onSelectModel}
            onSelectReasoning={cb.onSelectReasoning}
            onToggleFast={cb.onToggleFast}
            onSelectPermission={cb.onSelectPermission}
            onSendMessage={(text) => cb.onSendChatMessage(pane.id, activeTab.id, text)}
            onResolvePermission={(msgId, decision) =>
              cb.onResolvePermission(pane.id, activeTab.id, msgId, decision)
            }
            onCompleteWorking={(msgId, elapsedSec) =>
              cb.onCompleteWorking(pane.id, activeTab.id, msgId, elapsedSec)
            }
            onOpenNewTab={() => cb.onAddNewTab(pane.id)}
            onSplitTerminal={() => cb.onSplitFromChat(pane.id, "terminal")}
            onSplitBrowser={() => cb.onSplitFromChat(pane.id, "browser")}
            tourPlaying={cb.tourPlaying}
          />
        )}

        {activeTab.kind === "browser" && (
          <BrowserTabView paneId={pane.id} tab={activeTab} cb={cb} />
        )}

        {activeTab.kind === "terminal" && (
          <TerminalPane
            key={activeTab.id}
            embedded
            focused={isFocused}
            title={activeTab.title}
            promptMode={activeTab.promptMode}
            typedCommand={activeTab.typedCommand}
            onNewTab={() => cb.onAddNewTab(pane.id)}
          />
        )}

        {activeTab.kind === "newtab" && (
          // Keyed by tab: each New Tab is its own composer, and opening one runs its focus-on-open.
          <NewTabPane
            key={activeTab.id}
            embedded
            compact={cb.totalPanes > 1}
            project={cb.project}
            machine={cb.machine}
            selectedModel={cb.selectedModel}
            reasoning={cb.reasoning}
            fastMode={cb.fastMode}
            permissionMode={cb.permissionMode}
            modelPickerOpen={cb.modelPickerPaneId === pane.id}
            tourPlaying={cb.tourPlaying}
            tourInput={cb.tourNewTabInput}
            tourOmnibarOpen={cb.tourOmnibarOpen}
            tourOmnibarInput={cb.tourOmnibarInput}
            tourProvider={cb.tourProvider}
            projectIndex={cb.projectIndex}
            machineIndex={cb.machineIndex}
            onSelectProject={cb.onSelectProject}
            onSelectMachine={cb.onSelectMachine}
            onNeedsApp={() => cb.onNeedsApp(pane.id)}
            onSelectPermission={cb.onSelectPermission}
            onToggleModelPicker={() => cb.onToggleModelPicker(pane.id)}
            onCloseModelPicker={cb.onCloseModelPicker}
            onSelectModel={cb.onSelectModel}
            onSelectReasoning={cb.onSelectReasoning}
            onToggleFast={cb.onToggleFast}
            onSubmitPrompt={(text) => cb.onNewTabSubmit(pane.id, activeTab.id, text)}
          />
        )}

        <PaneTryCard paneId={pane.id} cb={cb} newTab={activeTab.kind === "newtab"} />
      </div>
    </section>
  );
}

/**
 * Recursive split-pane tree renderer supporting arbitrary live horizontal/vertical splits,
 * interactive divider resizing, per-pane New Tab creation, and live cmux tab-drop previews.
 */
export function PaneRenderer({ node, cb }: { node: LayoutNode; cb: PaneRenderCallbacks }) {
  if (node.type === "pane") {
    return <PaneLeafView pane={node} cb={cb} />;
  }
  const isHorizontal = node.axis === "horizontal";
  const firstPct = `${(node.ratio * 100).toFixed(2)}%`;
  const secondPct = `${((1 - node.ratio) * 100).toFixed(2)}%`;

  return (
    <div
      className={`cm-split-node ${isHorizontal ? "is-row" : "is-col"}`}
      data-split-id={node.id}
    >
      <div className="cm-split-child" style={{ flexBasis: firstPct }}>
        <PaneRenderer node={node.first} cb={cb} />
      </div>
      <div
        role="separator"
        aria-orientation={isHorizontal ? "vertical" : "horizontal"}
        className={`cm-divider-handle ${isHorizontal ? "is-v" : "is-h"}`}
        onPointerDown={(e) => cb.onDividerPointerDown(e, node.id, node.axis)}
      />
      <div className="cm-split-child" style={{ flexBasis: secondPct }}>
        <PaneRenderer node={node.second} cb={cb} />
      </div>
    </div>
  );
}
