"use client";

import { useTranslations } from "next-intl";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { navigateBrowserTab } from "./browser-nav";
import { ChiefPane, INITIAL_CHIEF_ITEMS, type ChiefItem } from "./chief-pane";
import {
  ART_OVERLAY_LAYERS,
  InteractiveCommandPalette,
  type DemoBackgroundId,
  type PaletteSubpage,
} from "./command-palette";
import {
  DEFAULT_DEMO_MODEL,
  INITIAL_WORKSPACES,
  MACHINES,
  MODEL_CATALOG,
  PROJECTS,
  TOUR_SWITCH_MODEL,
  type DemoWorkspace,
  type ModelOption,
  type PermissionMode,
  type ProviderId,
  type ReasoningLevel,
} from "./interactive-data";
import { DemoWindowPortalContext } from "./demo-popover-portal";
import { InteractiveSidebar, SidebarToggleGlyph } from "./interactive-sidebar";
import { PaneDragGhost } from "./pane-drag-ghost";
import {
  PaneRenderer,
  WorkspaceDropOverlay,
  type DragHoverTarget,
  type PaneRenderCallbacks,
} from "./pane-renderer";
import {
  addTabToPane,
  closeTabInPane,
  computeDropPreview,
  countPanes,
  createBrowserTabItem,
  createChatTabItem,
  createNewTabItem,
  createTerminalTabItem,
  createWorkspaceLayout,
  defaultSampleDiff,
  findPane,
  findPaneByTabId,
  moveTabWithDrop,
  selectTabInPane,
  splitPaneWithTab,
  updateSplitRatio,
  updateTabInPane,
  type DropPreviewFrames,
  type LayoutNode,
  type PaneTab,
} from "./pane-tree";
import { DEMO_STAGE_W, TourCursor } from "./tour-cursor";
import {
  AUDIT_DURATION_SEC,
  SPAWNED_PRS_WS_ID,
  TOUR_CHIEF_PROMPT,
  TOUR_CUSTOM_WS_ID,
  buildChatExchange,
  buildInitialLayouts,
  buildTourSplitLayout,
  buildWorkspacesWithSpawn,
  classifyNewTabText,
  createAuditMessages,
  createChiefSpawnedItems,
  createSpawnedPrsMessages,
  createSpawnedPrsWorkspace,
  createTourWorkspaceData,
  findPaneByTabKind,
  firstPaneId,
} from "./tour-helpers";
import {
  TOUR_CHAPTERS,
  useDemoTour,
  type TourDriver,
  type TourStatus,
} from "./use-demo-tour";
import { usePaneDrag } from "./use-pane-drag";
import { TryInCmuxCard } from "./try-in-cmux";
import "./live-demo.css";
import "./live-demo-interactive.css";

function PlayIcon() {
  return (
    <svg width="11" height="12" viewBox="0 0 11 12" fill="currentColor" aria-hidden="true">
      <path d="M1.4 1.15a.8.8 0 0 1 1.2-.68l7.6 4.85a.8.8 0 0 1 0 1.36L2.6 11.53a.8.8 0 0 1-1.2-.68V1.15Z" />
    </svg>
  );
}

function PauseIcon() {
  return (
    <svg width="10" height="12" viewBox="0 0 10 12" fill="currentColor" aria-hidden="true">
      <rect x="1" y="1" width="2.8" height="10" rx="1" />
      <rect x="6.2" y="1" width="2.8" height="10" rx="1" />
    </svg>
  );
}

function StopIcon() {
  return (
    <svg width="10" height="10" viewBox="0 0 10 10" fill="currentColor" aria-hidden="true">
      <rect x="0.5" y="0.5" width="9" height="9" rx="2" />
    </svg>
  );
}

function CloseIcon() {
  return (
    <svg
      width="10"
      height="10"
      viewBox="0 0 10 10"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      aria-hidden="true"
    >
      <path d="m1.5 1.5 7 7m0-7-7 7" />
    </svg>
  );
}

/** The page's UI font: SF on Apple platforms, Inter elsewhere. */
function detectUiFont(): "system" | "inter" {
  const nav = navigator as Navigator & { userAgentData?: { platform?: string } };
  const platform = nav.userAgentData?.platform || navigator.platform || navigator.userAgent;
  return /Mac|iPhone|iPad|macOS/.test(platform) ? "system" : "inter";
}

function ReplayIcon() {
  return (
    <svg
      width="12"
      height="12"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M2.5 8a5.5 5.5 0 1 0 1.6-3.9L2.5 5.6" />
      <path d="M2.5 2.4v3.2h3.2" />
    </svg>
  );
}

function TourControlBar({
  status,
  chapterIdx,
  onStart,
  onPause,
  onResume,
  onStop,
  onDone,
  onJumpChapter,
}: {
  status: TourStatus;
  chapterIdx: number;
  onStart: () => void;
  onPause: () => void;
  onResume: () => void;
  onStop: () => void;
  onDone: () => void;
  onJumpChapter: (idx: number) => void;
}) {
  if (status === "idle") {
    return (
      <div className="cm-tour-bar" role="region" aria-label="Interactive tour controls">
        <button type="button" className="cm-tour-play-cta" onClick={onStart}>
          <span className="cm-tour-play-ic">
            <PlayIcon />
          </span>
          <span>Play tour</span>
        </button>
        <span className="cm-tour-hint">or click, type, and drag panes directly inside the window</span>
      </div>
    );
  }

  return (
    <div className="cm-tour-deck" role="region" aria-label="Tour playback">
      <div className="cm-tour-deck-top">
        <div className="cm-tour-actions">
          {status === "playing" ? (
            <>
              <button
                type="button"
                className="cm-tour-ctl primary is-icon"
                aria-label="Pause"
                title="Pause"
                onClick={onPause}
              >
                <PauseIcon />
              </button>
              <button
                type="button"
                className="cm-tour-ctl is-icon"
                aria-label="Stop"
                title="Stop"
                onClick={onStop}
              >
                <StopIcon />
              </button>
            </>
          ) : status === "paused" ? (
            <>
              <button
                type="button"
                className="cm-tour-ctl primary is-icon"
                aria-label="Resume"
                title="Resume"
                onClick={onResume}
              >
                <PlayIcon />
              </button>
              <button
                type="button"
                className="cm-tour-ctl is-icon"
                aria-label="Stop"
                title="Stop"
                onClick={onStop}
              >
                <StopIcon />
              </button>
            </>
          ) : (
            <>
              <button
                type="button"
                className="cm-tour-ctl primary is-icon"
                aria-label="Done"
                title="Done"
                onClick={onDone}
              >
                <CloseIcon />
              </button>
              <button
                type="button"
                className="cm-tour-ctl is-icon"
                aria-label="Replay tour"
                title="Replay tour"
                onClick={onStart}
              >
                <ReplayIcon />
              </button>
            </>
          )}
        </div>

        <div className="cm-tour-chapters" role="tablist" aria-label="Tour chapters">
          {TOUR_CHAPTERS.map((ch, idx) => {
            const active = idx === chapterIdx && status !== "finished";
            const done = idx < chapterIdx || status === "finished";
            return (
              <button
                key={ch.id}
                type="button"
                role="tab"
                aria-selected={active}
                className={`cm-tour-ch${active ? " on" : ""}${done ? " done" : ""}`}
                onClick={() => onJumpChapter(idx)}
              >
                <span className="cm-tour-ch-num">{idx + 1}</span>
                <span className="cm-tour-ch-lbl">{ch.label}</span>
              </button>
            );
          })}
        </div>
      </div>
    </div>
  );
}

/**
 * What a visitor's New Tab entry opens: an address opens a browser tab; a
 * prompt or a command gets the Download card (null), since only the real app
 * runs agents and shells.
 */
function buildNewTabSubmission(text: string, tabId: string): PaneTab | null {
  if (classifyNewTabText(text) !== "url") return null;
  return { ...navigateBrowserTab(createBrowserTabItem("github-pr", tabId), text), browserBack: [] };
}

type TryPrompt = { paneId: string; text: string } | null;

/** A visitor's own prompt in a pane (not Chief). */
// The window rests on the tree painting, the same one the tour picks.
const DEFAULT_BACKGROUND: DemoBackgroundId = "desktop";

const paneTryPrompt = (prompt: TryPrompt) => (prompt && prompt.paneId !== "chief" ? prompt : null);

/** A visitor's own Chief message. */
const chiefTryText = (prompt: TryPrompt) => (prompt?.paneId === "chief" ? prompt.text : null);

type DemoWindowStageProps = {
  stageRef: React.RefObject<HTMLDivElement | null>;
  rigRef: React.RefObject<HTMLDivElement | null>;
  scale: number;
  resetting: boolean;
  monet: boolean;
  mountArtLayers: boolean;
  effectiveBackground: DemoBackgroundId;
  sidebarOpen: boolean;
  isChief: boolean;
  activeId: string;
  workspaces: DemoWorkspace[];
  activeLayout: LayoutNode | null;
  paneCallbacks: PaneRenderCallbacks;
  chiefItems: ChiefItem[];
  chiefTyping: boolean;
  chiefDraft: string;
  effectiveDrag: { sourcePaneId: string; tab: PaneTab; x: number; y: number } | null;
  dropPreview: DropPreviewFrames | null;
  isRailDragging: boolean;
  paletteQuery: string | null;
  paletteSel: number;
  paletteSubpage: PaletteSubpage;
  activeBackground: DemoBackgroundId;
  camera: { tx: number; ty: number; zoom: number };
  cursor: Parameters<typeof TourCursor>[0]["cursor"];
  tourLocked: boolean;
  onStopTour: () => void;
  onToggleSidebar: () => void;
  onClearModelPicker: () => void;
  onSelectChief: () => void;
  onSelectWorkspace: (id: string) => void;
  onOpenNewWorkspace: () => void;
  onTogglePalette: () => void;
  onChiefDraftChange: (v: string) => void;
  onChiefSend: (text: string) => void;
  onChiefStopTyping: () => void;
  onChangePaletteQuery: (q: string) => void;
  onChangePaletteSel: (i: number) => void;
  onPreviewBackground: (id: DemoBackgroundId | null) => void;
  onBackToPaletteRoot: () => void;
  onRunCommand: (id: string) => void;
  onSelectBackground: (id: DemoBackgroundId) => void;
  onClosePalette: () => void;
  canGoBack: boolean;
  canGoForward: boolean;
  onBack: () => void;
  onForward: () => void;
  onReorderWorkspace: (id: string, beforeId: string | null) => void;
  /** A visitor's own Chief message: the Download card over Chief's composer. */
  chiefTryText: string | null;
  onDismissTry: () => void;
};

function DemoWindowStage({ stageRef, rigRef, ...p }: DemoWindowStageProps) {
  const tTry = useTranslations("next.tryInCmux");
  const [windowEl, setWindowEl] = useState<HTMLDivElement | null>(null);
  return (
    <div
      ref={stageRef}
      className={`stage cm-stage${p.effectiveDrag ? " is-dragging" : ""}`}
      style={{ transform: `scale(${p.scale || 1})` }}
      onPointerDownCapture={p.tourLocked ? undefined : p.onStopTour}
      onClick={p.tourLocked ? undefined : p.onClearModelPicker}
    >
      <div className="cm-camera-viewport">
        <div
          ref={rigRef}
          className={`cm-camera-rig${p.resetting ? " is-resetting" : ""}${p.tourLocked ? " is-tour-locked" : ""}`}
          style={{
            transform: `translate3d(${p.camera.tx}px, ${p.camera.ty}px, 0) scale(${p.camera.zoom})`,
          }}
        >
          <div ref={setWindowEl} className={`cm-window${p.monet ? " is-monet" : ""}`}>
            <DemoWindowPortalContext.Provider value={windowEl}>
            {p.mountArtLayers &&
              ART_OVERLAY_LAYERS.map((layer) => (
                <div
                  key={layer.id}
                  className={`cm-art-layer${p.effectiveBackground === layer.id ? " on" : ""}`}
                  style={{ backgroundImage: layer.backgroundImage }}
                  aria-hidden="true"
                />
              ))}
            <div className="cm-monet-scrim" aria-hidden="true" />

            <InteractiveSidebar
              workspaces={p.workspaces}
              activeId={p.activeId}
              showNewTabRow={p.activeId === "workspace-22"}
              collapsed={!p.sidebarOpen}
              onToggleSidebar={p.onToggleSidebar}
              onSelectChief={p.onSelectChief}
              onSelectWorkspace={p.onSelectWorkspace}
              onOpenNewTab={p.onOpenNewWorkspace}
              onOpenPalette={p.onTogglePalette}
              canGoBack={p.canGoBack}
              canGoForward={p.canGoForward}
              onBack={p.onBack}
              onForward={p.onForward}
              onReorder={p.onReorderWorkspace}
            />

            {p.sidebarOpen && <div className="cm-vdivider" aria-hidden="true" />}

            <div className={`cm-workspace-area${!p.sidebarOpen ? " is-sb-collapsed" : ""}`}>
              {!p.sidebarOpen && (
                <div className="cm-collapsed-chrome">
                  <div className="cm-lights" aria-hidden="true">
                    <span className="cm-light-r" />
                    <span className="cm-light-y" />
                    <span className="cm-light-g" />
                  </div>
                  <button
                    type="button"
                    className="cm-sb-ctrl-btn"
                    data-tour="sb-toggle-reopen"
                    title="Show sidebar"
                    aria-label="Show sidebar"
                    onClick={p.onToggleSidebar}
                  >
                    <SidebarToggleGlyph />
                  </button>
                </div>
              )}
              {p.isChief ? (
                <ChiefPane
                  items={p.chiefItems}
                  typing={p.chiefTyping}
                  draft={p.chiefDraft}
                  onDraftChange={p.onChiefDraftChange}
                  onSendMessage={p.onChiefSend}
                  onStopTyping={p.onChiefStopTyping}
                  onJumpToWorkspace={p.onSelectWorkspace}
                  onUserInteract={p.onStopTour}
                />
              ) : (
                p.activeLayout && <PaneRenderer node={p.activeLayout} cb={p.paneCallbacks} />
              )}
              <WorkspaceDropOverlay preview={p.dropPreview} />
              {p.isChief && p.chiefTryText !== null && (
                <TryInCmuxCard
                  detail={tTry("chief")}
                  onDismiss={p.onDismissTry}
                />
              )}
            </div>

            {p.effectiveDrag && !p.isRailDragging && (
              <PaneDragGhost
                tab={p.effectiveDrag.tab}
                x={p.effectiveDrag.x}
                y={p.effectiveDrag.y}
              />
            )}

            {p.paletteQuery !== null && (
              <InteractiveCommandPalette
                query={p.paletteQuery}
                sel={p.paletteSel}
                subpage={p.paletteSubpage}
                activeBackground={p.activeBackground}
                locked={p.tourLocked}
                onChangeQuery={p.onChangePaletteQuery}
                onChangeSel={p.onChangePaletteSel}
                onPreviewBackground={p.onPreviewBackground}
                onBackToRoot={p.onBackToPaletteRoot}
                onRunCommand={p.onRunCommand}
                onSelectBackground={p.onSelectBackground}
                onClose={p.onClosePalette}
              />
            )}
            </DemoWindowPortalContext.Provider>
          </div>

          <TourCursor cursor={p.cursor} />
        </div>

        {p.tourLocked && (
          <div
            className="cm-tour-lock"
            data-tour="tour-lock"
            aria-hidden="true"
            onPointerDown={(e) => {
              e.preventDefault();
              e.stopPropagation();
            }}
            onMouseDown={(e) => {
              e.preventDefault();
              e.stopPropagation();
            }}
            onClick={(e) => {
              e.preventDefault();
              e.stopPropagation();
            }}
          />
        )}
      </div>
    </div>
  );
}

type TourDragPreview = {
  sourcePaneId: string;
  tab: PaneTab;
  x: number;
  y: number;
  dropTarget: DragHoverTarget | null;
};

/** Your own drag wins over the tour's scripted one. */
function pickDrag<D>(
  own: D | null,
  ownTarget: DragHoverTarget | null,
  tour: TourDragPreview | null,
): { drag: D | TourDragPreview | null; target: DragHoverTarget | null } {
  if (own) return { drag: own, target: ownTarget };
  return { drag: tour, target: tour?.dropTarget ?? null };
}

function resolveDropPreview(
  isChief: boolean,
  layout: LayoutNode | null,
  drag: { sourcePaneId: string; tab: PaneTab } | null,
  target: DragHoverTarget | null,
): DropPreviewFrames | null {
  if (isChief || !layout || !drag || !target || target.zone === "tabbar") return null;
  return computeDropPreview(layout, drag.sourcePaneId, drag.tab.id, target.paneId, target.zone);
}

/** The tour is running (playing or paused), so the window ignores the visitor. */
const isTourLive = (status: string) => status === "playing" || status === "paused";

/**
 * Interactive, pixel-matched cmux NEXT window for /next with a prominent guided "Play tour"
 * experience (live macOS cursor, typing, Chief spawning agents, model picker, tabs, splits,
 * pane drag-and-drop, Command Palette, shortcut keycap HUD, and clamped zoom/pan camera).
 */
export function LiveDemo({ label }: { label: string }) {
  const boxRef = useRef<HTMLDivElement>(null);
  const stageRef = useRef<HTMLDivElement>(null);
  const rigRef = useRef<HTMLDivElement>(null);
  const chiefReplyTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const resetTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const auditStartRef = useRef<number | null>(null);
  const wsCounterRef = useRef<number>(23);

  const [scale, setScale] = useState(0);
  const [uiFont, setUiFont] = useState<"system" | "inter">("system");
  const [resetting, setResetting] = useState<boolean>(false);

  const [workspaces, setWorkspaces] = useState<DemoWorkspace[]>(() => INITIAL_WORKSPACES);
  const [layouts, setLayouts] = useState<Record<string, LayoutNode>>(() =>
    buildInitialLayouts(INITIAL_WORKSPACES),
  );
  const layoutsRef = useRef(layouts);
  useEffect(() => {
    layoutsRef.current = layouts;
  }, [layouts]);
  const [activeId, setActiveId] = useState<string>("greeting");
  const [focusedPaneId, setFocusedPaneId] = useState<string | null>("pane-term-greeting");
  const [backgroundId, setBackgroundId] = useState<DemoBackgroundId>(DEFAULT_BACKGROUND);
  const [previewBackgroundId, setPreviewBackgroundId] = useState<DemoBackgroundId | null>(null);
  const [sidebarOpen, setSidebarOpen] = useState<boolean>(true);
  const [selectedModel, setSelectedModel] = useState<ModelOption>(DEFAULT_DEMO_MODEL);
  const [reasoning, setReasoning] = useState<ReasoningLevel>("Medium");
  const [fastMode, setFastMode] = useState<boolean>(false);
  const modelPrefs = useRef(new Map<string, { reasoning: ReasoningLevel; fast: boolean }>());
  const [permissionMode, setPermissionMode] = useState<PermissionMode>("bypass");
  const [projectIdx, setProjectIdx] = useState<number>(0);
  const [machineIdx, setMachineIdx] = useState<number>(0);
  const [modelPickerPaneId, setModelPickerPaneId] = useState<string | null>(null);
  const [paletteQuery, setPaletteQuery] = useState<string | null>(null);
  const [paletteSel, setPaletteSel] = useState<number>(0);
  const [paletteSubpage, setPaletteSubpage] = useState<PaletteSubpage>("root");

  const effectiveBackground = previewBackgroundId ?? backgroundId;
  const monet = effectiveBackground !== "none";

  const [chiefItems, setChiefItems] = useState<ChiefItem[]>(() => INITIAL_CHIEF_ITEMS);
  const [chiefTyping, setChiefTyping] = useState<boolean>(false);
  const [chiefDraft, setChiefDraft] = useState<string>("");

  const [tourNewTabInput, setTourNewTabInput] = useState<string | null>(null);
  const [tourOmnibarOpen, setTourOmnibarOpen] = useState<boolean>(false);
  const [tourOmnibarInput, setTourOmnibarInput] = useState<string | null>(null);
  const [tourProvider, setTourProvider] = useState<ProviderId | null>(null);
  const [tourDrag, setTourDrag] = useState<TourDragPreview | null>(null);
  // A visitor's own prompt (paneId, or "chief"): answered with a Download card.
  const [tryPrompt, setTryPrompt] = useState<{ paneId: string; text: string } | null>(null);
  // The sidebar's back and forward arrows walk the workspaces you opened.
  const [wsHistory, setWsHistory] = useState<{ back: string[]; forward: string[] }>({
    back: [],
    forward: [],
  });

  const isChief = activeId === "chief";
  const activeWs = workspaces.find((w) => w.id === activeId) ?? workspaces[1];
  const activeLayout: LayoutNode | null = isChief
    ? null
    : (layouts[activeWs.id] ?? createWorkspaceLayout(activeWs));

  const project = PROJECTS[projectIdx];
  const machine = MACHINES[machineIdx];

  useLayoutEffect(() => {
    const el = boxRef.current;
    if (!el) return;
    const fit = () => setScale(el.clientWidth / DEMO_STAGE_W || 1);
    fit();
    const ro = new ResizeObserver(fit);
    ro.observe(el);
    setUiFont(detectUiFont());
    return () => ro.disconnect();
  }, []);

  useEffect(
    () => () => {
      clearTimeout(chiefReplyTimerRef.current);
      clearTimeout(resetTimerRef.current);
    },
    [],
  );

  const mutateLayoutFor = useCallback(
    (wsId: string, updater: (layout: LayoutNode) => LayoutNode) => {
      setLayouts((prev) => {
        const ws = workspaces.find((w) => w.id === wsId) ?? workspaces[1];
        const current = prev[wsId] ?? createWorkspaceLayout(ws);
        return { ...prev, [wsId]: updater(current) };
      });
    },
    [workspaces],
  );

  const mutateActiveLayout = useCallback(
    (updater: (layout: LayoutNode) => LayoutNode) => {
      if (isChief) return;
      mutateLayoutFor(activeWs.id, updater);
    },
    [activeWs.id, isChief, mutateLayoutFor],
  );

  const createFreshWorkspace = useCallback(() => {
    const num = wsCounterRef.current;
    wsCounterRef.current += 1;
    const id = `ws-custom-${num}`;
    const newWs: DemoWorkspace = {
      id,
      title: `workspace-${num}`,
      kind: "newtab",
      chatTabTitle: "New Tab",
      messages: [],
      browserTab: "github-pr",
      diffTitle: "git diff",
      diffLines: defaultSampleDiff(false),
    };
    setWorkspaces((prev) => [prev[0], newWs, ...prev.slice(1)]);
    setLayouts((prev) => ({ ...prev, [id]: createWorkspaceLayout(newWs) }));
    setActiveId(id);
    setSelectedModel(DEFAULT_DEMO_MODEL);
    setReasoning("Medium");
    setFastMode(false);
  }, []);

  const closePalette = useCallback(() => {
    setPaletteQuery(null);
    setPaletteSubpage("root");
    setPreviewBackgroundId(null);
  }, []);

  const selectBackground = useCallback((id: DemoBackgroundId) => {
    setBackgroundId(id);
    closePalette();
  }, [closePalette]);

  const clearTourTransient = useCallback(() => {
    setTourNewTabInput(null);
    setTourOmnibarOpen(false);
    setTourOmnibarInput(null);
    setTourProvider(null);
    setTourDrag(null);
    setPreviewBackgroundId(null);
  }, []);

  const seedStateForChapter = useCallback((chapterIdx: number) => {
    clearTimeout(chiefReplyTimerRef.current);
    // A visitor's pending "try it in cmux" card belongs to the old state, not the fresh tour.
    setTryPrompt(null);
    setTourNewTabInput(null);
    setTourOmnibarOpen(false);
    setTourOmnibarInput(null);
    setTourProvider(null);
    setTourDrag(null);
    setPaletteQuery(null);
    setPaletteSubpage("root");
    setModelPickerPaneId(null);
    setChiefDraft("");
    setChiefTyping(false);
    setPreviewBackgroundId(null);
    setSidebarOpen(true);

    const spawnedStatus = chapterIdx >= 2 ? "dot" : chapterIdx >= 1 ? "spinner" : null;
    const includeCustom = chapterIdx >= 2;
    const wsList = buildWorkspacesWithSpawn(spawnedStatus, includeCustom);
    const nextLayouts = buildInitialLayouts(wsList);

    if (chapterIdx === 1) {
      const spawned = createSpawnedPrsWorkspace("spinner", Date.now());
      nextLayouts[SPAWNED_PRS_WS_ID] = createWorkspaceLayout(spawned);
    }

    if (chapterIdx === 2) {
      const startedAt = Date.now() - 1000;
      auditStartRef.current = startedAt;
      const ws = createTourWorkspaceData();
      const chatTab = createChatTabItem(
        "Audit webhook retries",
        createAuditMessages(startedAt),
        undefined,
        TOUR_SWITCH_MODEL.provider,
      );
      nextLayouts[ws.id] = {
        id: `pane-nt-${ws.id}`,
        type: "pane",
        tabs: [chatTab],
        activeTabId: chatTab.id,
      };
    } else if (chapterIdx === 3) {
      const startedAt = Date.now() - 7000;
      auditStartRef.current = startedAt;
      nextLayouts[TOUR_CUSTOM_WS_ID] = buildTourSplitLayout(false, startedAt);
    } else if (chapterIdx >= 4) {
      const startedAt = Date.now() - 9500;
      auditStartRef.current = startedAt;
      nextLayouts[TOUR_CUSTOM_WS_ID] = buildTourSplitLayout(true, startedAt);
    } else {
      auditStartRef.current = null;
    }

    const wsWithSpinner =
      chapterIdx >= 2
        ? wsList.map((w) => (w.id === TOUR_CUSTOM_WS_ID ? { ...w, status: "spinner" as const } : w))
        : wsList;

    setWorkspaces(wsWithSpinner);
    setLayouts(nextLayouts);
    setChiefItems(
      chapterIdx >= 1
        ? createChiefSpawnedItems(TOUR_CHIEF_PROMPT)
        : INITIAL_CHIEF_ITEMS,
    );
    setSelectedModel(chapterIdx >= 2 ? TOUR_SWITCH_MODEL : DEFAULT_DEMO_MODEL);
    setReasoning(chapterIdx >= 2 ? "High" : "Medium");
    setFastMode(false);

    const activeByChapter = [
      "greeting",
      SPAWNED_PRS_WS_ID,
      TOUR_CUSTOM_WS_ID,
      TOUR_CUSTOM_WS_ID,
      TOUR_CUSTOM_WS_ID,
    ];
    setActiveId(activeByChapter[chapterIdx] ?? "greeting");
    setFocusedPaneId(chapterIdx === 0 ? "pane-term-greeting" : null);
  }, []);

  const tourDriver = useMemo<TourDriver>(
    () => ({
      seedStateForChapter,
      selectChief: () => {
        setModelPickerPaneId(null);
        setPaletteQuery(null);
        setActiveId("chief");
      },
      setChiefDraft,
      sendChiefTourMessage: (text: string) => {
        setChiefDraft("");
        setChiefItems((prev) => [
          ...prev,
          { id: `tour-out-${Date.now()}`, kind: "outgoing", text, receipt: "Read 5:49 PM" },
        ]);
      },
      setChiefTyping,
      deliverChiefSpawn: () => {
        setChiefTyping(false);
        setChiefItems(createChiefSpawnedItems(TOUR_CHIEF_PROMPT));
        const spawned = createSpawnedPrsWorkspace("spinner", Date.now());
        setWorkspaces((prev) =>
          prev.some((w) => w.id === spawned.id) ? prev : [prev[0], spawned, ...prev.slice(1)],
        );
        setLayouts((prev) => ({ ...prev, [spawned.id]: createWorkspaceLayout(spawned) }));
      },
      openSpawnedWorkspace: () => {
        const startedAt = Date.now();
        const spawned = createSpawnedPrsWorkspace("spinner", startedAt);
        setWorkspaces((prev) =>
          prev.map((w) => (w.id === SPAWNED_PRS_WS_ID ? { ...w, status: "spinner" } : w)),
        );
        setLayouts((prev) => ({ ...prev, [SPAWNED_PRS_WS_ID]: createWorkspaceLayout(spawned) }));
        setActiveId(SPAWNED_PRS_WS_ID);
      },
      createTourWorkspace: () => {
        const ws = createTourWorkspaceData();
        setWorkspaces((prev) =>
          prev.some((w) => w.id === ws.id) ? prev : [prev[0], ws, ...prev.slice(1)],
        );
        setLayouts((prev) => ({ ...prev, [ws.id]: createWorkspaceLayout(ws) }));
        setActiveId(ws.id);
      },
      openModelPicker: () => {
        setModelPickerPaneId(`pane-nt-${TOUR_CUSTOM_WS_ID}`);
      },
      setTourProvider,
      pickModel: (modelId: string) => {
        const found = MODEL_CATALOG.find((m) => m.id === modelId);
        if (found) setSelectedModel(found);
      },
      pickReasoning: (r: ReasoningLevel) => {
        setReasoning(r);
        setModelPickerPaneId(null);
        setTourProvider(null);
      },
      setNewTabInput: setTourNewTabInput,
      setTourOmnibarOpen,
      setTourOmnibarInput,
      submitNewTabPrompt: () => {
        const startedAt = Date.now();
        auditStartRef.current = startedAt;
        const chatTab = createChatTabItem(
          "Audit webhook retries",
          createAuditMessages(startedAt),
          undefined,
          TOUR_SWITCH_MODEL.provider,
        );
        setWorkspaces((prev) =>
          prev.map((w) => (w.id === TOUR_CUSTOM_WS_ID ? { ...w, status: "spinner" } : w)),
        );
        setLayouts((prev) => {
          const cur = prev[TOUR_CUSTOM_WS_ID];
          if (!cur) return prev;
          const paneId = firstPaneId(cur);
          return {
            ...prev,
            [TOUR_CUSTOM_WS_ID]: {
              id: paneId,
              type: "pane",
              tabs: [chatTab],
              activeTabId: chatTab.id,
            },
          };
        });
      },
      addNewTabInActivePane: () => {
        setLayouts((prev) => {
          const cur = prev[TOUR_CUSTOM_WS_ID];
          if (!cur) return prev;
          return {
            ...prev,
            [TOUR_CUSTOM_WS_ID]: addTabToPane(cur, firstPaneId(cur), createNewTabItem()),
          };
        });
      },
      quickOpenBrowser: () => {
        setLayouts((prev) => {
          const cur = prev[TOUR_CUSTOM_WS_ID];
          if (!cur || cur.type !== "pane") return prev;
          const tabId = cur.activeTabId;
          return {
            ...prev,
            [TOUR_CUSTOM_WS_ID]: updateTabInPane(cur, cur.id, tabId, () =>
              createBrowserTabItem("x-home", tabId),
            ),
          };
        });
      },
      splitTerminalRight: () => {
        setLayouts((prev) => {
          const cur = prev[TOUR_CUSTOM_WS_ID];
          if (!cur) return prev;
          return {
            ...prev,
            [TOUR_CUSTOM_WS_ID]: splitPaneWithTab(
              cur,
              firstPaneId(cur),
              createTerminalTabItem("zsh", defaultSampleDiff(true), undefined, {
                promptMode: true,
                typedCommand: "",
              }),
              "right",
            ),
          };
        });
      },
      setTourTerminalCommand: (cmd: string) => {
        setLayouts((prev) => {
          const cur = prev[TOUR_CUSTOM_WS_ID];
          if (!cur) return prev;
          const hit = findPaneByTabKind(cur, "terminal");
          if (!hit) return prev;
          return {
            ...prev,
            [TOUR_CUSTOM_WS_ID]: updateTabInPane(cur, hit.pane.id, hit.tab.id, (tab) => ({
              ...tab,
              promptMode: true,
              typedCommand: cmd,
            })),
          };
        });
      },
      commitTourTerminalCommand: () => {
        setLayouts((prev) => {
          const cur = prev[TOUR_CUSTOM_WS_ID];
          if (!cur) return prev;
          const hit = findPaneByTabKind(cur, "terminal");
          if (!hit) return prev;
          return {
            ...prev,
            [TOUR_CUSTOM_WS_ID]: updateTabInPane(cur, hit.pane.id, hit.tab.id, (tab) => ({
              ...tab,
              promptMode: false,
              typedCommand: undefined,
            })),
          };
        });
      },
      previewDragAt: (x: number, y: number, showDropTop: boolean) => {
        const tree = layoutsRef.current[TOUR_CUSTOM_WS_ID];
        if (!tree) return;
        const browserHit = findPaneByTabKind(tree, "browser");
        const termHit = findPaneByTabKind(tree, "terminal");
        if (!browserHit || !termHit) return;
        setTourDrag({
          sourcePaneId: browserHit.pane.id,
          tab: browserHit.tab,
          x,
          y,
          dropTarget: showDropTop ? { paneId: termHit.pane.id, zone: "top" } : null,
        });
      },
      commitDragTopRight: () => {
        setTourDrag(null);
        setLayouts((prev) => ({
          ...prev,
          [TOUR_CUSTOM_WS_ID]: buildTourSplitLayout(true, auditStartRef.current),
        }));
      },
      clearTourTransient,
      openPalette: (q: string) => {
        setModelPickerPaneId(null);
        setPaletteSubpage("root");
        setPaletteQuery(q);
        setPaletteSel(0);
      },
      openBackgroundPicker: () => {
        setPaletteSubpage("background");
        setPaletteQuery("");
        setPaletteSel(0);
        setPreviewBackgroundId(null);
      },
      previewBackground: (id: DemoBackgroundId | null, selIdx?: number) => {
        setPreviewBackgroundId(id);
        if (selIdx !== undefined) setPaletteSel(selIdx);
      },
      selectBackground,
      completeAuditTurn: () => {
        const elapsedSec = auditStartRef.current
          ? Math.max(10, Math.min(14, Math.round((Date.now() - auditStartRef.current) / 1000)))
          : AUDIT_DURATION_SEC;
        auditStartRef.current = null;
        setWorkspaces((prev) =>
          prev.map((w) => (w.id === TOUR_CUSTOM_WS_ID ? { ...w, status: undefined } : w)),
        );
        setLayouts((prev) => {
          const cur = prev[TOUR_CUSTOM_WS_ID];
          if (!cur) return prev;
          const hit = findPaneByTabKind(cur, "chat");
          if (!hit) return prev;
          return {
            ...prev,
            [TOUR_CUSTOM_WS_ID]: updateTabInPane(cur, hit.pane.id, hit.tab.id, (tab) => ({
              ...tab,
              messages: createAuditMessages(null, elapsedSec),
            })),
          };
        });
      },
    }),
    [clearTourTransient, seedStateForChapter, selectBackground],
  );

  const tour = useDemoTour(rigRef, tourDriver);

  const stopTourOnInteract = useCallback(() => {
    if (tour.status === "playing" || tour.status === "paused") {
      tour.stop();
    }
  }, [tour]);

  const handleAnimatedReset = useCallback(() => {
    clearTimeout(resetTimerRef.current);
    tour.stop();
    setResetting(true);
    resetTimerRef.current = setTimeout(() => {
      seedStateForChapter(0);
      resetTimerRef.current = setTimeout(() => setResetting(false), 60);
    }, 220);
  }, [seedStateForChapter, tour]);

  const { activeDrag, dropTarget, startTabDrag, startDividerDrag } = usePaneDrag({
    stageRef,
    scale,
    activeLayout,
    onUserInteract: stopTourOnInteract,
    onActivateTab: (paneId, tabId) => {
      setModelPickerPaneId(null);
      setFocusedPaneId(paneId);
      mutateActiveLayout((l) => selectTabInPane(l, paneId, tabId));
    },
    onCommitDrop: (sourcePaneId, tabId, targetPaneId, zone, insertIndex) => {
      const cur = layoutsRef.current[activeId];
      if (!cur) return;
      const next = moveTabWithDrop(cur, sourcePaneId, tabId, targetPaneId, zone, insertIndex);
      setLayouts((prev) => ({ ...prev, [activeId]: next }));
      const landedPane = findPaneByTabId(next, tabId);
      if (landedPane) setFocusedPaneId(landedPane.id);
    },
    onResizeSplit: (splitId, ratio) => {
      mutateActiveLayout((l) => updateSplitRatio(l, splitId, ratio));
    },
  });

  const runCommand = useCallback(
    (cmdId: string) => {
      stopTourOnInteract();
      setModelPickerPaneId(null);

      const targetWsId = isChief ? "greeting" : activeWs.id;
      const targetLayout = layouts[targetWsId] ?? createWorkspaceLayout(INITIAL_WORKSPACES[1]);
      // Split and add to the pane you last clicked, like cmux NEXT.
      const paneId =
        focusedPaneId && findPane(targetLayout, focusedPaneId) ? focusedPaneId : firstPaneId(targetLayout);

      const handlers: Record<string, () => void> = {
        newTab: () => {
          setActiveId(targetWsId);
          mutateLayoutFor(targetWsId, (l) => addTabToPane(l, paneId, createNewTabItem()));
        },
        splitRight: () => {
          setActiveId(targetWsId);
          mutateLayoutFor(targetWsId, (l) =>
            splitPaneWithTab(l, paneId, createTerminalTabItem("zsh", defaultSampleDiff(true)), "right"),
          );
        },
        splitDown: () => {
          setActiveId(targetWsId);
          mutateLayoutFor(targetWsId, (l) => splitPaneWithTab(l, paneId, createNewTabItem(), "bottom"));
        },
        newBrowserTab: () => {
          setActiveId(targetWsId);
          mutateLayoutFor(targetWsId, (l) => addTabToPane(l, paneId, createBrowserTabItem("localhost")));
        },
        newAgentChat: () => {
          setActiveId(targetWsId);
          const { userMsg, assistantMsg } = buildChatExchange("/prime", selectedModel.name, reasoning);
          mutateLayoutFor(targetWsId, (l) =>
            addTabToPane(
              l,
              paneId,
              createChatTabItem("Agent chat", [userMsg, assistantMsg], undefined, selectedModel.provider),
            ),
          );
        },
        newWorkspace: () => createFreshWorkspace(),
        openChief: () => setActiveId("chief"),
        setBackground: () => {
          setPaletteSubpage("background");
          setPaletteQuery("");
          setPaletteSel(0);
        },
        resetPanes: () => seedStateForChapter(0),
      };
      handlers[cmdId]?.();
    },
    [
      activeWs.id,
      createFreshWorkspace,
      focusedPaneId,
      isChief,
      layouts,
      mutateLayoutFor,
      reasoning,
      seedStateForChapter,
      selectedModel.name,
      selectedModel.provider,
      stopTourOnInteract,
    ],
  );

  const handleManualChiefSend = useCallback(
    (text: string) => {
      stopTourOnInteract();
      setChiefDraft("");
      setTryPrompt({ paneId: "chief", text });
    },
    [stopTourOnInteract],
  );

  /** Open a workspace from the sidebar, remembering where you were for Back. */
  const visitWorkspace = useCallback(
    (id: string) => {
      if (id !== activeId) {
        setWsHistory((h) => ({ back: [...h.back, activeId].slice(-20), forward: [] }));
      }
      setActiveId(id);
    },
    [activeId],
  );

  const stepWorkspaceHistory = (direction: "back" | "forward") => {
    stopTourOnInteract();
    const { back, forward } = wsHistory;
    const exists = (id: string) => id === "chief" || workspaces.some((w) => w.id === id);
    if (direction === "back") {
      const target = [...back].reverse().find(exists);
      if (!target) return;
      setWsHistory({ back: back.slice(0, back.lastIndexOf(target)), forward: [activeId, ...forward] });
      openWorkspace(target);
      return;
    }
    const target = forward.find(exists);
    if (!target) return;
    setWsHistory({ back: [...back, activeId], forward: forward.slice(forward.indexOf(target) + 1) });
    openWorkspace(target);
  };

  const reorderWorkspace = (id: string, beforeId: string | null) => {
    stopTourOnInteract();
    setWorkspaces((prev) => {
      const moving = prev.find((w) => w.id === id);
      if (!moving) return prev;
      const rest = prev.filter((w) => w.id !== id);
      const at = beforeId ? rest.findIndex((w) => w.id === beforeId) : rest.length;
      return [...rest.slice(0, at < 0 ? rest.length : at), moving, ...rest.slice(at < 0 ? rest.length : at)];
    });
  };

  const tourLocked = isTourLive(tour.status);

  const handleKeyDown = (e: React.KeyboardEvent) => {
    if (tourLocked) return;
    if (e.key === "Escape") {
      setModelPickerPaneId(null);
      setPaletteQuery(null);
      setPaletteSubpage("root");
      setPreviewBackgroundId(null);
      return;
    }
    if (!(e.metaKey || e.ctrlKey)) return;
    const k = e.key.toLowerCase();
    if (k === "k") {
      e.preventDefault();
      stopTourOnInteract();
      setModelPickerPaneId(null);
      setPaletteSubpage("root");
      setPreviewBackgroundId(null);
      setPaletteQuery((cur) => (cur === null ? "" : null));
      setPaletteSel(0);
    } else if (k === "d") {
      e.preventDefault();
      runCommand(e.shiftKey ? "splitDown" : "splitRight");
    }
  };

  const markWorkspaceRead = (id: string) =>
    setWorkspaces((prev) =>
      prev.map((w) => (w.id === id && w.status === "dot" ? { ...w, status: undefined } : w)),
    );

  // The pane whose unread notification the active workspace's dot stands for.
  const attentionPaneId =
    !isChief && workspaces.find((w) => w.id === activeId)?.status === "dot" ? `pane-term-${activeId}` : null;

  /** Keeps the selected model when a visitor switches workspaces. */
  const rememberWorkspaceModel = (modelId: string) => {
    if (isChief) return;
    setWorkspaces((prev) => prev.map((w) => (w.id === activeId ? { ...w, modelId } : w)));
  };

  const handleSelectWorkspace = (id: string) => {
    stopTourOnInteract();
    setModelPickerPaneId(null);
    setPaletteQuery(null);
    visitWorkspace(id);
    openWorkspace(id);
  };

  /**
   * Makes `id` the active workspace with its own state: the pane to focus, its model and
   * reasoning, and its read dot. The sidebar and Back/Forward both use it; history is theirs.
   */
  function openWorkspace(id: string) {
    setActiveId(id);
    const targetWs = workspaces.find((w) => w.id === id);
    // An unread dot is a terminal's notification: its pane keeps the white
    // attention ring until it is focused, so land on the chat beside it.
    const ringPane = targetWs?.status === "dot" && layouts[id] ? findPane(layouts[id], `pane-term-${id}`) : null;
    setFocusedPaneId(ringPane ? `pane-chat-${id}` : `pane-term-${id}`);
    const model = MODEL_CATALOG.find((m) => m.id === targetWs?.modelId) ?? DEFAULT_DEMO_MODEL;
    selectComposerModel(model, targetWs?.reasoning);
    // Blue dots are unread indicators. One whose terminal can show the ring stays until that pane is
    // focused; any other is read on opening. Persistent workspace colors stay either way.
    if (!ringPane) markWorkspaceRead(id);
  }

  function selectComposerModel(model: ModelOption, fallback: ReasoningLevel = "Medium") {
    const prefs = modelPrefs.current.get(model.id);
    setSelectedModel(model);
    setReasoning(prefs?.reasoning ?? fallback);
    setFastMode(prefs?.fast ?? false);
  }

  const { drag: effectiveDrag, target: effectiveDropTarget } = pickDrag(activeDrag, dropTarget, tourDrag);
  const dropPreview = resolveDropPreview(isChief, activeLayout, effectiveDrag, effectiveDropTarget);

  const paneCallbacks: PaneRenderCallbacks = {
    project,
    machine,
    selectedModel,
    reasoning,
    fastMode,
    permissionMode,
    modelPickerPaneId,
    tourPlaying: tourLocked,
    tourNewTabInput,
    tourOmnibarOpen,
    tourOmnibarInput,
    tourProvider,
    draggingTabId: effectiveDrag?.tab.id ?? null,
    railDrag: activeDrag?.rail ?? null,
    focusedPaneId,
    attentionPaneId,
    totalPanes: activeLayout ? countPanes(activeLayout) : 1,
    onFocusPane: (paneId) => {
      setFocusedPaneId(paneId);
      if (paneId === attentionPaneId) markWorkspaceRead(activeId);
    },
    onSelectTab: (paneId, tabId) => {
      stopTourOnInteract();
      setModelPickerPaneId(null);
      setFocusedPaneId(paneId);
      mutateActiveLayout((l) => selectTabInPane(l, paneId, tabId));
    },
    onAddNewTab: (paneId) => {
      stopTourOnInteract();
      setModelPickerPaneId(null);
      mutateActiveLayout((l) => addTabToPane(l, paneId, createNewTabItem()));
    },
    onCloseTab: (paneId, tabId) => {
      stopTourOnInteract();
      setModelPickerPaneId(null);
      mutateActiveLayout((l) => closeTabInPane(l, paneId, tabId));
    },
    onTabPointerDown: startTabDrag,
    onDividerPointerDown: startDividerDrag,
    projectIndex: projectIdx,
    machineIndex: machineIdx,
    onSelectProject: (index) => {
      stopTourOnInteract();
      setProjectIdx(index);
    },
    onSelectMachine: (index) => {
      stopTourOnInteract();
      setMachineIdx(index);
    },
    onNeedsApp: (paneId) => {
      stopTourOnInteract();
      setTryPrompt({ paneId, text: "" });
    },
    onSelectPermission: (mode) => {
      stopTourOnInteract();
      setPermissionMode(mode);
    },
    onToggleModelPicker: (paneId) => {
      stopTourOnInteract();
      setModelPickerPaneId((cur) => (cur === paneId ? null : paneId));
    },
    onCloseModelPicker: () => setModelPickerPaneId(null),
    onSelectModel: (m) => {
      stopTourOnInteract();
      selectComposerModel(m);
      // The workspace remembers the pick, so leaving and coming back keeps it (as in the app).
      rememberWorkspaceModel(m.id);
      if (modelPickerPaneId) {
        mutateActiveLayout((l) => {
          const targetTabId = findPane(l, modelPickerPaneId)?.activeTabId;
          if (!targetTabId) return l;
          return updateTabInPane(l, modelPickerPaneId, targetTabId, (tab) =>
            tab.kind === "chat" ? { ...tab, agentProvider: m.provider } : tab,
          );
        });
      }
    },
    onSelectReasoning: (r) => {
      stopTourOnInteract();
      modelPrefs.current.set(selectedModel.id, { reasoning: r, fast: fastMode });
      setReasoning(r);
    },
    onToggleFast: () => {
      stopTourOnInteract();
      modelPrefs.current.set(selectedModel.id, { reasoning, fast: !fastMode });
      setFastMode(!fastMode);
    },
    onSendChatMessage: (paneId, _tabId, text) => {
      stopTourOnInteract();
      setTryPrompt({ paneId, text });
    },
    onResolvePermission: (paneId, tabId, messageId, decision) => {
      stopTourOnInteract();
      mutateActiveLayout((l) =>
        updateTabInPane(l, paneId, tabId, (tab) => ({
          ...tab,
          messages: (tab.messages ?? []).map((m) =>
            m.id === messageId && m.permissionCard
              ? { ...m, permissionCard: { ...m.permissionCard, resolved: decision } }
              : m,
          ),
        })),
      );
    },
    onCompleteWorking: (paneId, tabId, messageId, elapsedSec) => {
      if (activeWs.id === TOUR_CUSTOM_WS_ID) {
        auditStartRef.current = null;
        setWorkspaces((prev) =>
          prev.map((w) => (w.id === TOUR_CUSTOM_WS_ID ? { ...w, status: undefined } : w)),
        );
      } else if (activeWs.id === SPAWNED_PRS_WS_ID) {
        setWorkspaces((prev) =>
          prev.map((w) => (w.id === SPAWNED_PRS_WS_ID ? { ...w, status: undefined } : w)),
        );
        mutateActiveLayout((l) =>
          updateTabInPane(l, paneId, tabId, (tab) => ({
            ...tab,
            messages: createSpawnedPrsMessages(null, elapsedSec),
          })),
        );
        return;
      }
      mutateActiveLayout((l) =>
        updateTabInPane(l, paneId, tabId, (tab) => ({
          ...tab,
          messages: (tab.messages ?? []).map((m) =>
            m.id === messageId
              ? { ...m, working: undefined, workedLabel: `Worked for ${elapsedSec}s` }
              : m,
          ),
        })),
      );
    },
    onNewTabSubmit: (paneId, tabId, text) => {
      stopTourOnInteract();
      const nextTab = buildNewTabSubmission(text, tabId);
      if (!nextTab) {
        setTryPrompt({ paneId, text });
        return;
      }
      mutateActiveLayout((l) => updateTabInPane(l, paneId, tabId, () => nextTab));
    },
    onSplitFromChat: (paneId, kind) => {
      stopTourOnInteract();
      const newTab =
        kind === "terminal"
          ? createTerminalTabItem("zsh", defaultSampleDiff(false))
          : createBrowserTabItem("localhost");
      mutateActiveLayout((l) => splitPaneWithTab(l, paneId, newTab, "right"));
    },
    onSplitPane: (paneId, direction) => {
      stopTourOnInteract();
      mutateActiveLayout((l) => splitPaneWithTab(l, paneId, createNewTabItem(), direction));
    },
    onNewBrowserTab: (paneId) => {
      stopTourOnInteract();
      mutateActiveLayout((l) => addTabToPane(l, paneId, createBrowserTabItem("x-home")));
    },
    onUpdateTab: (paneId, tabId, update) => {
      stopTourOnInteract();
      mutateActiveLayout((l) => updateTabInPane(l, paneId, tabId, update));
    },
    tryPrompt: paneTryPrompt(tryPrompt),
    onDismissTryPrompt: () => setTryPrompt(null),
  };

  return (
    <div
      className="cmux-demo-shell"
      // Clicking a pane body leaves focus on <body>, so ⌘D and ⌘K never reached
      // this handler. Take focus on any click that lands on nothing focusable.
      tabIndex={-1}
      onPointerDown={(e) => {
        const focusable = (e.target as HTMLElement).closest(
          "input, textarea, select, button, a, [tabindex], [contenteditable]",
        );
        if (!focusable || focusable === e.currentTarget) {
          e.currentTarget.focus({ preventScroll: true });
        }
      }}
      onKeyDown={handleKeyDown}
    >
      <div
        ref={boxRef}
        className="cmux-demo"
        data-ui={uiFont}
        data-ready={scale ? "" : undefined}
        role="region"
        aria-label={label}
      >
        <DemoWindowStage
          stageRef={stageRef}
          rigRef={rigRef}
          scale={scale}
          resetting={resetting}
          monet={monet}
          mountArtLayers={
            paletteQuery !== null || tour.status !== "idle" || backgroundId !== "none"
          }
          effectiveBackground={effectiveBackground}
          sidebarOpen={sidebarOpen}
          isChief={isChief}
          activeId={activeId}
          workspaces={workspaces}
          activeLayout={activeLayout}
          paneCallbacks={paneCallbacks}
          chiefItems={chiefItems}
          chiefTyping={chiefTyping}
          chiefDraft={chiefDraft}
          effectiveDrag={effectiveDrag}
          dropPreview={dropPreview}
          isRailDragging={Boolean(activeDrag?.rail)}
          paletteQuery={paletteQuery}
          paletteSel={paletteSel}
          paletteSubpage={paletteSubpage}
          activeBackground={backgroundId}
          camera={tour.camera}
          cursor={tour.cursor}
          tourLocked={tourLocked}
          onStopTour={stopTourOnInteract}
          onToggleSidebar={() => {
            stopTourOnInteract();
            setSidebarOpen((open) => !open);
          }}
          onClearModelPicker={() => {
            if (modelPickerPaneId) setModelPickerPaneId(null);
          }}
          onSelectChief={() => {
            stopTourOnInteract();
            setModelPickerPaneId(null);
            setPaletteQuery(null);
            visitWorkspace("chief");
          }}
          onSelectWorkspace={handleSelectWorkspace}
          onOpenNewWorkspace={() => runCommand("newWorkspace")}
          onTogglePalette={() => {
            stopTourOnInteract();
            setModelPickerPaneId(null);
            setPaletteSubpage("root");
            setPaletteQuery((cur) => (cur === null ? "" : null));
            setPaletteSel(0);
          }}
          onChiefDraftChange={setChiefDraft}
          onChiefSend={handleManualChiefSend}
          onChiefStopTyping={() => {
            clearTimeout(chiefReplyTimerRef.current);
            setChiefTyping(false);
          }}
          onChangePaletteQuery={setPaletteQuery}
          onChangePaletteSel={setPaletteSel}
          onPreviewBackground={setPreviewBackgroundId}
          onBackToPaletteRoot={() => {
            setPaletteSubpage("root");
            setPaletteQuery("");
            setPaletteSel(0);
            setPreviewBackgroundId(null);
          }}
          onRunCommand={(id) => runCommand(id)}
          onSelectBackground={(id) => {
            stopTourOnInteract();
            selectBackground(id);
          }}
          canGoBack={wsHistory.back.length > 0}
          canGoForward={wsHistory.forward.length > 0}
          onBack={() => stepWorkspaceHistory("back")}
          onForward={() => stepWorkspaceHistory("forward")}
          onReorderWorkspace={reorderWorkspace}
          chiefTryText={chiefTryText(tryPrompt)}
          onDismissTry={() => setTryPrompt(null)}
          onClosePalette={closePalette}
        />
      </div>

      <TourControlBar
        status={tour.status}
        chapterIdx={tour.chapterIdx}
        onStart={() => tour.start(0)}
        onPause={tour.pause}
        onResume={tour.resume}
        onStop={tour.stop}
        onDone={handleAnimatedReset}
        onJumpChapter={(idx) => tour.start(idx)}
      />
    </div>
  );
}
