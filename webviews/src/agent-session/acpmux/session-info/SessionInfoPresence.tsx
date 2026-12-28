import { observeElementResize, observeElementsResize } from "../../../ui/sharedResizeObserver";
import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { SessionInfoCloudControl } from "../hybrid/SessionInfoCloud";
import { createPortal, flushSync } from "react-dom";
import { usePresence } from "../../../ui/presence";
import { useChatDisplay } from "../chatDisplay";
import { CHAT_LAYOUT_EVENT, chatColumnOf, useChatSizing } from "../chatWidth";
import { FIND_HIDE_EVENT, FIND_OPEN_EVENT } from "../conversation/chatFind";
import { type HeaderPullRequest } from "../header/headerState";
import { useTabRow } from "../header/tabRow";
import { useT } from "../i18n";
import { transcriptColumn, type AcpmuxRow, type AcpmuxSnapshot } from "../model";
import { compactingUsage } from "../usageStats";
import { GalleryDialog } from "../summary/GalleryDialog";
import { waitingSubagents } from "../summary/subagentStatusListModel";
import type { Artifact } from "../conversation/artifactPreview";
import type { StartedSession } from "../started/startedSessions";
import { headerStatus, visibleChanges } from "./changesSectionModel";
import { useChangesStatuses, useStableUrls, withHeader } from "./changesStatus";
import { type AccessGrant } from "./EnvironmentSection";
import { SubagentBanner, SubagentTitle } from "./SubagentScopeHeader";
import { SUBAGENT_HEADER } from "./subagentScopeHeaderModel";
import { subagentBackLabel, type SubagentScope } from "./subagentScope";
import { setSessionInfoSection, useSessionInfoState, type SessionInfoSectionId } from "./sessionInfoState";
import { type ProcessRegistry } from "./processes";
import type { WorkflowAgent, WorkflowSummary } from "../summary/workflow";
import { useUnderSessionInfo } from "./underSessionInfo";
import { useNativeSessionInfoHost } from "./native/host";
import { useSameValue } from "./sameValue";
import { LazyNativeSessionInfo } from "./native/LazyNativeSessionInfo";
import {
  FLOAT_MARGIN,
  pushes,
  pushedWidth,
  sessionInfoFits,
  sessionInfoPopover,
  sessionInfoStage,
  SESSION_INFO_CLEAR,
  sessionInfoClear,
  findBarCramped,
  pushedRoom,
  chatContentOverflow,
  SIDE_PANEL,
  sessionInfoTopOffset,
  nativeSessionInfoTop,
  type PaneRoom,
  paneRoom,
  DISMISS_KEEPERS,
  SESSION_INFO_TOGGLE,
  openOutputFile,
  inlines,
} from "./sessionInfoModel";
import {
  LazySessionInfoPanel as MemoSessionInfoPanel,
  LazySessionInfoSections as MemoSessionInfoSections,
} from "./LazySessionInfo";
import type { ResumeActions } from "../subagents/ResumeControl";
import { useCountedRender } from "../perfRender";
import { useChangeCounts, type ReadChanges } from "./changeCounts";
import { usageEntries } from "./usageEntries";
import { chatPlace } from "../chatMachine";
import { agentSideRowsOf } from "./agentSide";
import type { SessionInfoLists } from "./useSessionInfo";
import { useStableCallback } from "./useStableCallback";

/// How long after an output click a narrowing counts as that diff's split.
const SPLIT_SETTLE_MS = 2000;
/// Shell's pin on the transcript column while Session Info pushes (sessionInfo.css).
const SESSION_INFO_COLUMN = "--acpmux-session-info-column";
/// How far the column moves left while pushing (sessionInfo.css --acpmux-session-info-shift).
const SESSION_INFO_ROOM = "--acpmux-session-info-room";
/// The animated column shift (sessionInfo.css, a registered custom property).
const SHIFT = "--acpmux-session-info-shift";
/// Whether the chat column is sliding (its shift transition runs on the shell's main).
const columnSliding = (shell: HTMLElement) => {
  const main = shell.querySelector<HTMLElement>(":scope > .acpmux-main");
  // Reading animations flushes styles first, so a slide set a moment ago is seen.
  if (!main || typeof main.getAnimations !== "function") return false;
  return main.getAnimations().some((animation) => (animation as CSSTransition).transitionProperty === SHIFT);
};

/// AppKit's top in page CSS pixels, below the same header or shared tab row as the web panel.
function nativeTop(shell: HTMLElement | null | undefined, tabRowHeight: number, nativeRowTools = false): number {
  const header = shell ? Number.parseFloat(getComputedStyle(shell).getPropertyValue("--acpmux-header-height")) : NaN;
  return nativeSessionInfoTop(shell?.getBoundingClientRect().top ?? 0, tabRowHeight, header, nativeRowTools);
}

/// Composer stack height (`.acpmux-dock` in `shell`) while `on`: from its highest child's top to the
/// shell's foot. A new chat's dock is `display: contents` (bottomStack.css), so only children have boxes.
/// One ResizeObserver on dock and children (a MutationObserver re-observes), disconnected when `on` goes
/// false or the shell changes. Changes draw in the same frame (flushSync, like VirtualTranscript);
/// a scheduled render drew the old foot over the grown stack.
export function useDockHeight(shell: HTMLElement | null | undefined, on: boolean): number {
  const [height, setHeight] = useState(0);
  useLayoutEffect(() => {
    const dock = on ? shell?.querySelector<HTMLElement>(".acpmux-dock") : null;
    if (!shell || !dock) return;
    const readHeight = (): number | undefined => {
      const shellBox = shell.getBoundingClientRect();
      if (shellBox.width <= 0 && shellBox.height <= 0 && shell.clientWidth <= 0 && shell.clientHeight <= 0) {
        return undefined;
      }
      let top = Infinity;
      const dockBox = dock.getBoundingClientRect();
      if (dockBox.height > 0) top = Math.min(top, dockBox.top);
      const { children } = dock;
      for (let i = 0; i < children.length; i += 1) {
        const box = children[i]!.getBoundingClientRect();
        if (box.height > 0) top = Math.min(top, box.top);
      }
      return top === Infinity ? 0 : Math.max(0, Math.round(shellBox.bottom - top));
    };
    let last = readHeight();
    if (last !== undefined) setHeight(last);
    let observing = false;
    const prepareRead = (): (() => void) | undefined => {
      const next = readHeight();
      if (next === undefined || next === last) return;
      const commit = () => {
        last = next;
        setHeight(next);
      };
      return observing ? () => flushSync(commit) : commit;
    };
    const stops = new Map<Element, () => void>();
    const syncObserved = () => {
      const current = new Set<Element>();
      current.add(dock);
      const { children } = dock;
      for (let i = 0; i < children.length; i += 1) current.add(children[i]!);
      for (const [el, stop] of stops) {
        if (!current.has(el)) {
          stop();
          stops.delete(el);
        }
      }
      for (const el of current) {
        if (!stops.has(el)) stops.set(el, observeElementResize(el, prepareRead));
      }
    };
    syncObserved();
    observing = true;
    const children = new MutationObserver(() => {
      syncObserved();
      prepareRead()?.();
    });
    children.observe(dock, { childList: true });
    return () => {
      children.disconnect();
      for (const stop of stops.values()) stop();
      stops.clear();
    };
  }, [shell, on]);
  return height;
}

const UNMEASURED: PaneRoom = { width: 0, side: 0, height: 0 };
const samePaneRoom = (a: PaneRoom, b: PaneRoom) => a.width === b.width && a.side === b.side && a.height === b.height;
/// The chat's room, followed as the pane resizes and the side panel changes (`beside`); width 0 until
/// measured. A resize draws in the frame with the new width (observer runs after layout, before paint;
/// `flushSync`): plain state drew later, the panel floating over the narrowed transcript ("WHY DOES IT FLICKER").
export function usePaneRoom(shell: HTMLElement | null | undefined, live: boolean, beside: unknown): PaneRoom {
  const [room, setRoom] = useState<PaneRoom>(UNMEASURED);
  useLayoutEffect(() => {
    if (!shell || !live) return;
    const readRoom = (): PaneRoom | undefined => {
      if (shell.clientWidth <= 0 && shell.clientHeight <= 0) return undefined;
      return paneRoom(shell);
    };
    let last = readRoom();
    if (last) setRoom((current) => (samePaneRoom(current, last!) ? current : last!));
    const side = shell.querySelector<HTMLElement>(SIDE_PANEL);
    let observing = false;
    const stop = observeElementsResize([shell, side], () => {
      const next = readRoom();
      if (!next || (last && samePaneRoom(next, last))) return;
      const commit = () => {
        last = next;
        setRoom((current) => (samePaneRoom(current, next) ? current : next));
      };
      return observing ? () => flushSync(commit) : commit;
    });
    observing = true;
    return stop;
  }, [shell, live, beside]);
  return room;
}

/// Session Info while drawn: presence, width, folds, float or push, and its lists. A separate component,
/// so enter/exit phases, drag steps and folds draw only the panel, not the chat pane calling
/// useSessionInfo (one open drew that pane five times in a frame).
export const SessionInfoPresence = memo(function SessionInfoPresence({
  chat,
  shown,
  snapshot,
  lists,
  pullRequest,
  machineName,
  repository,
  cloudRepositoryAvailable,
  shell,
  grants,
  beside,
  wide,
  openedOutputAt,
  asked = false,
  onSuppress,
  onStepAside,
  onStepBack,
  registry,
  subagents,
  sessions,
  onSetRunningLimit,
  workflows,
  revealed,
  onRevealed,
  onStopProcess,
  onOpenOutput,
  onOpenSourceFile,
  onRemoveFolder,
  onOpenUrl,
  onOpenImage,
  readPromptImage,
  onOpenFolder,
  readChanges,
  onOpenChanges,
  onSaveEnvironment,
  onReconnectMcp,
  remoteControl,
  cloud,
  onCompact,
  onViewPrompt,
  onOpenChat,
  onShowUsage,
  onRender,
  onOpenDocument,
  onShowCall,
  onShowTurn,
  scope,
}: {
  /// Chat whose width and folds it draws (sessionInfoState.ts `useSessionInfoState`).
  chat: string | undefined;
  shown: boolean;
  /// Chat snapshot, rows as sections read them (`lists.rows`): same object while nothing else changed
  /// (useSessionInfo `panelSnapshot`).
  snapshot: AcpmuxSnapshot;
  /// What it lists of the rows (useSessionInfoLists).
  lists: SessionInfoLists;
  /// The chat's pull requests as the App read them (header state), already followed by the hook.
  pullRequest: HeaderPullRequest | undefined;
  machineName?: string;
  repository?: string;
  cloudRepositoryAvailable?: boolean;
  shell?: HTMLElement | null;
  grants?: readonly AccessGrant[];
  /// Side panel beside the chat; opening or closing re-measures the chat's room.
  beside?: unknown;
  /// A handoff review's form shows: measure whether the panel lies over the chat against it.
  wide?: boolean;
  /// When an output's diff was last opened (Date.now()).
  openedOutputAt: { readonly current: number };
  /// The person opened it in this pane (useSessionInfo), not only a saved open state.
  asked?: boolean;
  /// That diff's split left no room for the chat beside Session Info: it steps aside.
  onSuppress: () => void;
  /// A row opened something (folder, Changes, output): hide until it is gone (stepAside.ts);
  /// `onStepBack` restores at once (host refused the open).
  onStepAside: () => void;
  onStepBack: () => void;
  registry?: ProcessRegistry;
  subagents?: {
    views: Record<string, AcpmuxRow[]> | undefined;
    asks: ReadonlySet<string>;
    onOpen: (id: string) => void;
    /// Resume on a stopped subagent's line (subagents/ResumeControl.tsx): the chat's `resumeAgent`.
    resume?: ResumeActions;
  };
  sessions?: { list: readonly StartedSession[]; onOpen: (sessionId: string) => void };
  onSetRunningLimit?: (sessionId: string, maxRunning: number | null, from?: number) => Promise<unknown>;
  /// The chat's Claude workflows (Labs, App.tsx `workflows`), in Background tasks (WorkflowTasks.tsx).
  workflows?: {
    list: readonly WorkflowSummary[];
    onStop?: (id: string) => Promise<unknown>;
    onOpenAgent?: (agent: WorkflowAgent) => void;
  };
  revealed?: { section: SessionInfoSectionId; at: number };
  onRevealed: () => void;
  onStopProcess?: (id: string) => Promise<unknown>;
  onOpenOutput?: (path: string) => void;
  onOpenSourceFile?: (path: string) => unknown;
  onRemoveFolder?: (path: string) => Promise<unknown> | unknown;
  onOpenUrl?: (url: string) => void;
  onOpenImage?: (src: string, alt: string, path?: string) => void;
  /// Pasted image bytes by id, for its Sources row (direct.ts `promptImage`).
  readPromptImage?: (id: string) => Promise<string | undefined>;
  onOpenFolder?: (path: string) => void;
  /// Reads the chat folder's git changes for Environment's Changes row (changeCounts.ts);
  /// `onOpenChanges` opens its diff beside the chat.
  readChanges?: ReadChanges;
  onOpenChanges?: () => void;
  onSaveEnvironment?: () => Promise<unknown>;
  onReconnectMcp?: (server: string) => Promise<unknown>;
  remoteControl?: { on: boolean; set: (on: boolean) => void };
  /// Environment's cloud controls (hybrid/HybridMounts.tsx), in Remote Control's place.
  cloud?: SessionInfoCloudControl;
  onCompact?: () => void;
  onViewPrompt?: () => void;
  onOpenChat?: (sessionId: string) => void;
  /// Asks acpmux for every listed chat's usage (`_acpmux/sessions` `usage: true`) once per panel show;
  /// otherwise Usage shows the last read or nothing.
  onShowUsage?: () => void;
  onRender?: () => void;
  onOpenDocument?: (artifact: Artifact) => void;
  onShowCall?: (toolCallId: string) => boolean;
  onShowTurn?: (turnId: string) => void;
  /// The subagent it lists, while the pane shows one's own view.
  scope?: SubagentScope;
}) {
  onRender?.();
  useCountedRender("session-info:presence");
  const { width, sections } = useSessionInfoState(chat);
  const display = useChatDisplay();
  // Inline (Settings placement `inline`): a band atop the transcript in the chat's flow, drawn by the page
  // even where the App draws the native panel (which then closes).
  const inline = inlines(display.sessionInfo);
  const native = useNativeSessionInfoHost() && !inline;
  const t = useT();
  const [gallery, setGallery] = useState(false);
  const sizing = useChatSizing();
  // A display-owned or zoomed column is a new object every call: kept while its numbers match, so the
  // placement effect (column pin, CHAT_LAYOUT_EVENT) runs only on real changes, not per streamed token.
  const column = useSameValue(chatColumnOf(display, sizing.scale));
  // Slides in from the pane's right edge and out (ui/presence.ts), keeping sections while leaving.
  const presence = usePresence(shown && !native, "right");
  // Leaving: the column slides back as the panel slides out (sessionInfo.css).
  const leaving = !native && !!presence.leaving;
  const drawn = native ? shown : presence.present;
  // The chat's room: the pane less the side panel (a document); the floating panel keeps clear of that edge.
  const { width: paneWidth, side, height: paneHeight } = usePaneRoom(shell, drawn, beside);
  // How far chat content reaches past the expected column (chatContentOverflow), read while floating: a
  // panel that would cover any of it pushes the chat left (Leo, 2026-11-01: "why does the session info not push the layout left ever anymore"). Kept while pushed; reset to 0 on each open.
  const [overflow, setOverflow] = useState(0);
  // Three places by pane width: gutter, push into chat, over chat. Inline has one, atop the transcript,
  // at any width.
  const stage = inline
    ? "inline"
    : sessionInfoStage(display.sessionInfo, { width: paneWidth, height: paneHeight }, width, column, wide, overflow);
  // Inline band goes in the chat's stage under its header (sessionInfo.css orders it).
  const inlineHost = useInlineHost(shell, drawn && inline);
  const push = stage === "push";
  const overChat = stage === "overlay";
  // Pushing: width narrowed to keep a readable chat, and the room taken from the chat's right end,
  // by default only what the gutter lacks (pushedRoom).
  const panelWidth = push ? pushedWidth(paneWidth, width) : width;
  const room = push ? pushedRoom(paneWidth, panelWidth, column, overflow, pushes(display.sessionInfo)) : 0;
  // How far the panel reaches into the chat's right edge, for Find's bar (sessionInfoClear). The web panel
  // floats over the full width (column moves instead); the native panel takes room from the chat.
  const chatRoom = native ? room : 0;
  // Inline sits above the transcript, never beside Find's bar.
  const clear = inline ? 0 : sessionInfoClear(panelWidth, chatRoom);
  const cramped = !inline && findBarCramped(paneWidth - chatRoom, clear);
  // Over the chat, a short pane (POPOVER_BELOW_HEIGHT) or narrow one (useSessionInfo `narrow`) makes it a
  // popover hidden by outside clicks.
  const popover = sessionInfoPopover(paneHeight, overChat) || (overChat && !sessionInfoFits(paneWidth));
  // Open only from a saved state (new chat, relaunch), it waits where it would be a popover: steps aside
  // until the toggle, a running line's count or the palette opens it (cmuxterm-hq#6137: a 370px pane opened
  // with the panel over its Retry). Narrow panes are held in useSessionInfo, whose observer may run later,
  // so only a short pane's popover, and only on first draw: one showing as the window shrinks stays
  // (a resize never closes it; Leo, 2026-11-10).
  const drawnRoomy = useRef(false);
  useLayoutEffect(() => {
    if (!drawn) {
      drawnRoomy.current = false;
      return;
    }
    if (paneWidth <= 0) return;
    const short = sessionInfoPopover(paneHeight, overChat);
    if (!short) drawnRoomy.current = true;
    else if (!asked && !drawnRoomy.current) onSuppress();
  }, [drawn, paneWidth, paneHeight, overChat, asked, onSuppress]);
  useEffect(() => {
    const doc = shell?.ownerDocument;
    if (!native || !drawn || !popover || !doc) return;
    const away = (event: PointerEvent) => {
      const target = event.target as Element | null;
      if (target?.closest?.(`${SESSION_INFO_TOGGLE}, ${DISMISS_KEEPERS}`)) return;
      onSuppress();
    };
    doc.addEventListener("pointerdown", away, true);
    return () => doc.removeEventListener("pointerdown", away, true);
  }, [native, drawn, popover, shell, onSuppress]);
  // Over the chat in a taller pane, the card stops above the composer stack, followed while over the chat
  // (one ResizeObserver on the dock, disconnected otherwise). Its foot animates to it (sessionInfo.css).
  const stopsAboveComposer = overChat && !popover;
  const dockHeight = useDockHeight(shell, drawn && stopsAboveComposer);
  const tabRow = useTabRow();
  const tabRowHeight = tabRow.height;
  const sessionInfoTop = sessionInfoTopOffset(tabRowHeight, tabRow.nativeRowTools === true);
  const [measuredNativeTop, setMeasuredNativeTop] = useState(() =>
    native ? nativeTop(shell, tabRowHeight, tabRow.nativeRowTools === true) : 0,
  );
  useLayoutEffect(() => {
    if (!native) return;
    setMeasuredNativeTop(nativeTop(shell, tabRowHeight, tabRow.nativeRowTools === true));
  }, [native, shell, tabRowHeight, tabRow.nativeRowTools, drawn]);
  // The column slides only as the panel enters or leaves (sessionInfo.css data-session-info-sliding);
  // resizes or width-driven stage changes move it at once, in the new-size frame
  // (agent-pane-running-layout.test.ts).
  const wasDrawn = useRef(false);
  // Placement marker: a pushed column narrows the transcript, not the header (sessionInfo.css).
  // Floating moves nothing.
  useLayoutEffect(() => {
    if (!shell) return;
    wasDrawn.current = syncShellSessionInfoLayout(shell, {
      drawn,
      wasDrawn: wasDrawn.current,
      push,
      inline,
      paneWidth,
      column,
      native,
      leaving,
      room,
    });
  }, [shell, drawn, push, paneWidth, column, native, leaving, room, inline]);
  // Find in Chat's bar keeps left of the panel (sessionInfoClear, conversation.css .acpmux-find__bar).
  // Separate effect, so a width drag moves only the bar, with no chat layout event per frame.
  useLayoutEffect(() => {
    if (!shell || !drawn) return;
    shell.style.setProperty(SESSION_INFO_CLEAR, `${clear}px`);
    return () => {
      shell.style.removeProperty(SESSION_INFO_CLEAR);
    };
  }, [shell, drawn, clear]);
  // Where Find's bar is cramped beside the panel (findBarCramped), the panel steps aside when Find opens,
  // and Find steps aside when the toggle opens the panel over an open bar. Panel stays aside after Find
  // closes until its toggle.
  useEffect(() => {
    if (!shell || !drawn || !cramped) return;
    const away = () => onSuppress();
    // Cramped with both showing (toggle over the bar, or window narrowed): the bar steps aside, never the
    // panel, since a resize never closes it (Leo, 2026-11-10).
    if (shell.querySelector(".acpmux-find__bar"))
      shell.dispatchEvent(new (shell.ownerDocument.defaultView?.Event ?? Event)(FIND_HIDE_EVENT));
    shell.addEventListener(FIND_OPEN_EVENT, away);
    return () => shell.removeEventListener(FIND_OPEN_EVENT, away);
  }, [shell, drawn, cramped, onSuppress]);
  // Slide end: the column's own transition, else the panel's (a slide that moved nothing).
  useEffect(() => {
    const main = shell?.querySelector<HTMLElement>(":scope > .acpmux-main");
    if (!shell || !main) return;
    const ended = (event: TransitionEvent) => {
      if (!("sessionInfoSliding" in shell.dataset)) return;
      if (event.target === main ? event.propertyName === SHIFT : !columnSliding(shell))
        delete shell.dataset.sessionInfoSliding;
    };
    shell.addEventListener("transitionend", ended);
    shell.addEventListener("transitioncancel", ended);
    return () => {
      shell.removeEventListener("transitionend", ended);
      shell.removeEventListener("transitioncancel", ended);
    };
  }, [shell]);
  useLayoutEffect(() => {
    if (!shell) return;
    return () => {
      delete shell.dataset.sessionInfoSliding;
      delete shell.dataset.sessionInfoChatPlacement;
      shell.style.removeProperty("--acpmux-header-room");
      shell.style.removeProperty(SESSION_INFO_COLUMN);
      shell.style.removeProperty(SESSION_INFO_ROOM);
      delete shell.dataset.sessionInfoLeaving;
      shell.dispatchEvent(new (shell.ownerDocument.defaultView?.Event ?? Event)(CHAT_LAYOUT_EVENT));
    };
  }, [shell]);
  // A card under the panel (computer use live preview) reads its place from the shell. The web panel
  // floats at the pane's right; the native room is in the chat's row. Inline has no card under it.
  useUnderSessionInfo(
    shell,
    drawn && !inline,
    push && native,
    FLOAT_MARGIN,
    sessionInfoTop,
    push && native ? room : undefined,
  );
  // What sections list of the rows (useSessionInfoLists, read at pane render); a subagent's panel reads
  // only its own rows.
  const {
    summary,
    made,
    links,
    produced,
    outputFiles,
    artifacts,
    documents,
    agents,
    transcriptTasks,
    processes,
    toolCalls,
    rows: sectionRows,
    rowCount,
  } = lists;
  // Measured before paint, so a panel that would cover the chat never draws a frame over it. Re-run as
  // pane, panel or rows change while floating or pushing by less than its full room.
  const reading = drawn && (stage === "float" || (push && room < panelWidth + FLOAT_MARGIN));
  useLayoutEffect(() => {
    if (!drawn) {
      setOverflow(0);
      return;
    }
    if (!shell || !reading || wide) return;
    const main = shell.querySelector<HTMLElement>(":scope > .acpmux-main");
    let availableWidth: number;
    if (push && !native) {
      // The web panel's chat keeps the pane width and its column slides (sessionInfo.css): measure where the
      // column is now, not at the slide's end, else rows at their old place read as overflow, asking for more
      // room until push gave way to covering the chat.
      const shiftNow = main
        ? Number.parseFloat(
            main.ownerDocument.defaultView?.getComputedStyle(main).getPropertyValue("--acpmux-session-info-shift") ??
              "",
          ) || 0
        : 0;
      availableWidth = paneWidth - shiftNow;
    } else {
      // The chat's drawn width, not the target: mid-slide the chat is still wider.
      const drawnChat = main?.getBoundingClientRect().width ?? 0;
      availableWidth = drawnChat > 0 ? Math.min(paneWidth, drawnChat) : paneWidth - room;
    }
    const next = chatContentOverflow(shell, availableWidth, column, push ? paneWidth : undefined);
    // Only a larger reading sets it: an unchanged one still draws the panel once (React runs the component
    // before bailing out), per streamed row while pushing.
    if (next > overflow) setOverflow((current) => (next > current ? next : current));
  }, [shell, drawn, reading, wide, paneWidth, room, side, width, column, rowCount, push, overflow, native]);
  // After `summary`: read before its declaration, it threw every render (temporal dead zone).
  const usage = compactingUsage(summary?.usage, summary?.usageStats, summary?.contextBreakdown);
  const views = subagents?.views;
  const asks = subagents?.asks;
  // Environment's Changes: the folder's git changes, read as the panel shows and at each turn's end.
  const edits = useChangeCounts(
    readChanges,
    drawn,
    `${snapshot.sessionId ?? ""}\u0000${snapshot.isWorking ? "working" : "idle"}`,
  );
  const waiting = useSameValue(
    useMemo(() => (drawn && asks ? waitingSubagents(asks, views) : new Set<string>()), [drawn, asks, views]),
  );
  // Rest of what sections take from snapshot and App, kept stable. Only what sections draw of other
  // chats, not the list: it is new on any chat's change, redrawing every section (even mid-scroll). Usage's
  // rows (usageEntries.ts) keep identity until drawn content changes.
  const everyChat = drawn && !scope ? snapshot.sessions : undefined;
  const usageSessions = useSameValue(useMemo(() => usageEntries(everyChat), [everyChat]));
  const peerKinds = useSameValue(snapshot.peerKinds);
  // Where the chat runs beyond its summary (route, listed peer), for Environment's machine row.
  const place = useSameValue(chatPlace(snapshot));
  const startedList = useSameValue(scope ? undefined : sessions?.list);
  const workflowList = useSameValue(scope ? undefined : workflows?.list);
  // What waits on the agent's side (agentSide.ts): the chat's, never a subagent scope's.
  const agentSide = scope ? undefined : agentSideRowsOf(t, snapshot.surge, snapshot.queue);
  // A subagent, started chat or workflow agent opens in its own pane beside the chat: Session Info steps
  // aside as for folder and Changes, back when it closes (Lucas, 2026-11-06: "clicking on a subagent will close the session info summary menu, like how it does for files and changes"). One shown in place moves the panel to its scope, bringing it back.
  const openSubagentOwn = useStableCallback(subagents?.onOpen);
  const openSessionOwn = useStableCallback(sessions?.onOpen);
  const openWorkflowAgentOwn = useStableCallback(workflows?.onOpenAgent);
  const onOpenSubagent = useMemo(
    () =>
      openSubagentOwn &&
      ((id: string) => {
        onStepAside();
        openSubagentOwn(id);
      }),
    [openSubagentOwn, onStepAside],
  );
  const onOpenSession = useMemo(
    () =>
      openSessionOwn &&
      ((sessionId: string) => {
        onStepAside();
        openSessionOwn(sessionId);
      }),
    [openSessionOwn, onStepAside],
  );
  const onOpenWorkflowAgent = useMemo(
    () =>
      openWorkflowAgentOwn &&
      ((agent: WorkflowAgent) => {
        onStepAside();
        openWorkflowAgentOwn(agent);
      }),
    [openWorkflowAgentOwn, onStepAside],
  );
  const onStopWorkflow = useStableCallback(workflows?.onStop);
  const setRunningLimit = useStableCallback(onSetRunningLimit);
  const banner = useMemo(
    () =>
      scope && SUBAGENT_HEADER !== "title" ? <SubagentBanner scope={scope} variant={SUBAGENT_HEADER} /> : undefined,
    [scope],
  );
  // Every pull request's title, state, lines and checks from the App's cache, the folder's live
  // read over it (changesStatus.ts); asked for only while Changes is unfolded.
  const changes = useMemo(() => visibleChanges(made?.pullRequests ?? [], {}), [made?.pullRequests]);
  const prUrls = useStableUrls(changes);
  const { statuses: cached } = useChangesStatuses(prUrls, drawn, drawn && sections.changes);
  const statuses = useMemo(() => withHeader(cached, headerStatus(pullRequest)), [cached, pullRequest]);
  // An output's diff opens beside the chat. With Settings Push always, if the split leaves too little
  // room beside Session Info, it steps aside until the toggle. By default it stays, pushing or, under
  // 648px, over the chat above the composer.
  const roomy = !pushes(display.sessionInfo) || sessionInfoFits(paneWidth);
  const roomyRef = useRef(roomy);
  // Environment's project opens in Files as a tab right of the chat (App.tsx `onOpenFolder`), Changes
  // opens the folder's diff there, Outputs files open in cmux's file pages: Session Info steps aside, back
  // when closed (stepAside.ts; Leo, 2026-10-27: "why am i sent to a whole new thing instead of a tab opening on the right?").
  const openFolder = useMemo(
    () =>
      onOpenFolder &&
      ((path: string) => {
        onStepAside();
        onOpenFolder(path);
      }),
    [onOpenFolder, onStepAside],
  );
  const openChanges = useMemo(
    () =>
      onOpenChanges &&
      (() => {
        onStepAside();
        onOpenChanges();
      }),
    [onOpenChanges, onStepAside],
  );
  const openOutputPath = useCallback(
    (path: string) => {
      onStepAside();
      // A refused open (no gesture, denied path, missing file) shows nothing; the panel returns.
      void openOutputFile(path).then((opened) => {
        if (!opened) onStepBack();
      });
    },
    [onStepAside, onStepBack],
  );
  useEffect(() => {
    const was = roomyRef.current;
    roomyRef.current = roomy;
    if (was && !roomy && Date.now() - openedOutputAt.current < SPLIT_SETTLE_MS) onSuppress();
  }, [roomy, openedOutputAt, onSuppress]);
  // AppKit sits above the page; page popovers temporarily take the pane and restore it on close.
  if (native)
    return (
      <>
        {/* The App draws the panel over the page (AgentPaneView+SessionInfo.swift sessionInfoFrame: the
            pushed width and the float margin from the pane's right edge, left of a side panel). Pushing,
            the page keeps that same room in the shell's row, so the chat narrows beside the panel
            instead of lying under it (cmuxterm-hq#6137). */}
        {push && drawn && !gallery && room > 0 && (
          <div
            className="acpmux-session-info-room"
            aria-hidden="true"
            style={{
              width: Math.max(0, room - FLOAT_MARGIN),
              marginRight: Math.min(room, FLOAT_MARGIN),
            }}
          />
        )}
        <LazyNativeSessionInfo
          key={scope ? `${snapshot.sessionId}:subagent:${scope.agent.id}` : snapshot.sessionId}
          shown={drawn && !gallery}
          width={panelWidth}
          top={measuredNativeTop}
          side={side}
          foot={stopsAboveComposer ? dockHeight : undefined}
          overChat={overChat}
          label={t("sessionInfo.title")}
          title={scope ? `${t("sessionInfo.subagent")} · ${scope.agent.name}` : undefined}
          onBack={scope?.onBack}
          backLabel={scope ? subagentBackLabel(t, scope.parent) : undefined}
          summary={summary}
          usage={usage}
          machineName={machineName}
          peerKinds={snapshot.peerKinds}
          place={place}
          repository={repository}
          grants={scope ? undefined : grants}
          cloudRepositoryAvailable={cloudRepositoryAvailable}
          made={made}
          links={links}
          produced={produced}
          artifacts={artifacts}
          documents={documents}
          rows={sectionRows}
          agents={agents}
          waiting={waiting}
          statuses={statuses}
          processes={processes ?? []}
          listed={registry?.listed ?? false}
          transcriptTasks={transcriptTasks ?? []}
          agentSide={agentSide}
          sessions={scope ? [] : (sessions?.list ?? [])}
          workflows={scope ? [] : (workflows?.list ?? [])}
          agent={scope?.agent}
          onOpenSubagent={subagents?.onOpen}
          resumeSubagent={subagents?.resume}
          onOpenSession={sessions?.onOpen}
          allSessions={scope ? undefined : snapshot.sessions}
          onOpenChat={onOpenChat}
          onShowUsage={scope ? undefined : onShowUsage}
          onSetRunningLimit={onSetRunningLimit}
          onStopWorkflow={workflows?.onStop}
          onOpenWorkflowAgent={workflows?.onOpenAgent}
          onStopProcess={onStopProcess}
          onOpenOutput={onOpenOutput}
          onOpenSourceFile={onOpenSourceFile}
          onRemoveFolder={onRemoveFolder}
          onOpenUrl={onOpenUrl}
          onOpenDocument={onOpenDocument}
          onOpenArtifacts={rowCount > 0 ? () => setGallery(true) : undefined}
          onReconnectMcp={onReconnectMcp}
          remoteControl={scope ? undefined : remoteControl}
          cloud={scope ? undefined : cloud}
          onCompact={scope ? undefined : onCompact}
          onViewPrompt={scope ? undefined : onViewPrompt}
          onOpenFolder={openFolder}
          onShowCall={onShowCall}
          onShowTurn={onShowTurn}
          revealed={revealed}
          onRevealed={onRevealed}
        />
        {gallery && (
          <GalleryDialog
            rows={sectionRows}
            onClose={() => setGallery(false)}
            onOpenImage={
              onOpenImage &&
              ((src, alt, path) => {
                setGallery(false);
                onOpenImage(src, alt, path);
              })
            }
          />
        )}
      </>
    );
  if (!drawn) return null;
  // Inline, the band draws in the chat's stage under the header (useInlineHost); with no stage (New Tab, replay) it draws nothing.
  if (inline && !inlineHost) return null;
  const panel = (
    <MemoSessionInfoPanel
      title={scope && SUBAGENT_HEADER === "title" ? <SubagentTitle scope={scope} /> : undefined}
      width={panelWidth}
      placement={inline ? "inline" : push ? "push" : "overlay"}
      overlap={0}
      // Floating or pushing, it starts under the chat header (styles.css --acpmux-header-height; in the pane's tab row, that row's height) so the header's tools stay reachable.
      under={sessionInfoTop}
      // Floating or pushing, it stays left of a side panel beside the chat.
      side={side}
      foot={stopsAboveComposer ? dockHeight : undefined}
      onDismiss={popover ? onSuppress : undefined}
      presence={presence}
    >
      {/* Another chat's sections start drawn with what that chat has: none of its rows drops in. */}
      <MemoSessionInfoSections
        key={scope ? `${snapshot.sessionId}:subagent:${scope.agent.id}` : snapshot.sessionId}
        banner={banner}
        agent={scope?.agent}
        summary={summary}
        machineName={machineName}
        peerKinds={peerKinds}
        place={place}
        repository={repository}
        cloudRepositoryAvailable={cloudRepositoryAvailable}
        made={made}
        artifacts={artifacts}
        documents={documents}
        rows={sectionRows}
        outputFiles={outputFiles}
        produced={produced}
        toolCalls={toolCalls}
        agents={agents}
        waiting={waiting}
        onOpenSubagent={onOpenSubagent}
        resumeSubagent={subagents?.resume}
        statuses={statuses}
        processes={processes}
        listed={registry?.listed}
        transcriptTasks={transcriptTasks}
        agentSide={agentSide}
        // The chats the chat's agent started are the chat's.
        sessions={startedList}
        workflows={workflowList}
        onStopWorkflow={onStopWorkflow}
        onOpenWorkflowAgent={onOpenWorkflowAgent}
        onOpenSession={onOpenSession}
        // Usage lists every chat acpmux lists; a subagent's panel has none.
        usageSessions={usageSessions}
        onOpenChat={onOpenChat}
        onShowUsage={scope ? undefined : onShowUsage}
        onSetRunningLimit={setRunningLimit}
        revealed={revealed}
        onRevealed={onRevealed}
        onStopProcess={onStopProcess}
        sections={sections}
        onSection={setSessionInfoSection}
        onOpenSourceFile={onOpenSourceFile}
        onRemoveFolder={onRemoveFolder}
        onOpenUrl={onOpenUrl}
        onOpenImage={onOpenImage}
        readPromptImage={readPromptImage}
        onOpenFolder={openFolder}
        edits={edits}
        onOpenChanges={openChanges}
        onOpenOutputFile={openOutputPath}
        // Save keeps the chat's machine and folder, not a subagent's.
        onSaveEnvironment={scope ? undefined : onSaveEnvironment}
        onReconnectMcp={onReconnectMcp}
        remoteControl={scope ? undefined : remoteControl}
        cloud={scope ? undefined : cloud}
        // Compact ends the chat's context, not a subagent's.
        onCompact={scope ? undefined : onCompact}
        onViewPrompt={scope ? undefined : onViewPrompt}
        onOpenDocument={onOpenDocument}
        onShowCall={onShowCall}
        onShowTurn={onShowTurn}
      />
    </MemoSessionInfoPanel>
  );
  return inline && inlineHost ? createPortal(panel, inlineHost) : panel;
});

/// The chat's stage (App.tsx `.acpmux-stage`) where the inline band draws, while `on`. Re-found when the stage is redrawn (replay or New Tab giving way to the chat); watches only the shell's and chat's own children, never the transcript subtree.
const STAGE = ":scope > .acpmux-main > .acpmux-stage";
function useInlineHost(shell: HTMLElement | null | undefined, on: boolean): HTMLElement | null {
  const [host, setHost] = useState<HTMLElement | null>(null);
  useLayoutEffect(() => {
    if (!shell || !on) {
      setHost(null);
      return;
    }
    const find = () => setHost(shell.querySelector<HTMLElement>(STAGE));
    find();
    if (typeof MutationObserver !== "function") return;
    const observer = new MutationObserver(find);
    observer.observe(shell, { childList: true });
    const main = shell.querySelector(":scope > .acpmux-main");
    if (main) observer.observe(main, { childList: true });
    return () => observer.disconnect();
  }, [shell, on]);
  return host;
}

function syncShellSessionInfoLayout(
  shell: HTMLElement,
  state: {
    drawn: boolean;
    wasDrawn: boolean;
    push: boolean;
    inline: boolean;
    paneWidth: number;
    column: Parameters<typeof transcriptColumn>[1];
    native: boolean;
    leaving: boolean;
    room: number;
  },
): boolean {
  const { drawn, wasDrawn, push, inline, paneWidth, column, native, leaving, room } = state;
  if (!drawn) {
    delete shell.dataset.sessionInfoChatPlacement;
    delete shell.dataset.sessionInfoLeaving;
    delete shell.dataset.sessionInfoSliding;
    shell.style.removeProperty("--acpmux-header-room");
    shell.style.removeProperty(SESSION_INFO_COLUMN);
    shell.style.removeProperty(SESSION_INFO_ROOM);
    shell.dispatchEvent(new (shell.ownerDocument.defaultView?.Event ?? Event)(CHAT_LAYOUT_EVENT));
    return false;
  }
  shell.dataset.sessionInfoChatPlacement = push ? "push" : inline ? "inline" : "overlay";
  if (push && paneWidth > 0)
    shell.style.setProperty(SESSION_INFO_COLUMN, `${transcriptColumn(paneWidth, column).width}px`);
  else shell.style.removeProperty(SESSION_INFO_COLUMN);
  const shift = push && !native && !leaving ? room : 0;
  const opening = !wasDrawn;
  if (push && !native && (opening || leaving)) shell.dataset.sessionInfoSliding = "";
  else if ("sessionInfoSliding" in shell.dataset && !columnSliding(shell)) delete shell.dataset.sessionInfoSliding;
  shell.style.setProperty(SESSION_INFO_ROOM, `${shift}px`);
  shell.toggleAttribute("data-session-info-leaving", leaving);
  shell.dispatchEvent(new (shell.ownerDocument.defaultView?.Event ?? Event)(CHAT_LAYOUT_EVENT));
  if (paneWidth > 0) shell.style.setProperty("--acpmux-header-room", `${paneWidth}px`);
  return true;
}
