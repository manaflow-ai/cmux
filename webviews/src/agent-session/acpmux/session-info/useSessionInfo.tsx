import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { flushSync } from "react-dom";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode, useContext } from "react";
import { useChatDisplay } from "../chatDisplay";
import { useKept } from "./keptValue";
import { PanelToggle } from "../header/PanelToggle";
import { useHeaderState } from "../header/headerState";
import { useT } from "../i18n";
import { type AcpmuxRow, type AcpmuxSnapshot } from "../model";
import { registerPicker, ChatViewParked } from "../pickerOpeners";
import { opensProcessTerminal } from "../processTerminal";
import { chatGallery, type GalleryItem } from "../summary/chatGallery";
import { sessionSummary, type SessionSummary } from "../summary/sessionSummary";
import type { Artifact } from "../conversation/artifactPreview";
import type { StartedSession } from "../started/startedSessions";
import { type AccessGrant } from "./EnvironmentSection";
import type { SessionInfoCloudControl } from "../hybrid/SessionInfoCloud";
import { subagentProcesses, subagentSummary, withChatEnds, type SubagentScope } from "./subagentScope";
import {
  bindSessionInfoPane,
  sessionInfoPaneKey,
  setSessionInfoOpen,
  setSessionInfoSection,
  useSessionInfoOpen,
  type SessionInfoSectionId,
} from "./sessionInfoState";
import { outputArtifacts, outputLinks, type OutputArtifact, type OutputLink } from "./outputsSectionModel";
import { chatOutputs, type OutputFile } from "./chatOutputs";
import { producedLinks, type ProducedLink } from "./producedLinks";
import { type ProcessRegistry, type SessionInfoProcess } from "./processes";
import type { WorkflowAgent, WorkflowSummary } from "../summary/workflow";
import { useSameValue } from "./sameValue";
import {
  sessionInfoFits,
  sessionInfoShown,
  paneRoom,
  SESSION_INFO_TOGGLE,
  toolCallIds,
  inlines,
} from "./sessionInfoModel";
import { subagentsIn } from "../subagents/subagentRows";
import type { Subagent } from "../subagents/subagentFold";
import type { ResumeActions } from "../subagents/ResumeControl";
import { useStableProps } from "../stableProps";
import { type ReadChanges } from "./changeCounts";
import { useStepAside } from "./stepAside";
import { sameLink } from "../liveToolOutput";
import { SessionInfoPresence } from "./SessionInfoPresence";
import { useStableCallback } from "./useStableCallback";

/// Whether the pane lacks room for Session Info beside a readable chat (sessionInfoFits), tracked
/// while `live` as the pane resizes or the side panel (`beside`) toggles; undefined until measured.
function useNarrowPane(shell: HTMLElement | null | undefined, live: boolean, beside: unknown): boolean | undefined {
  const [narrow, setNarrow] = useState<boolean>();
  useLayoutEffect(() => {
    if (!shell || !live) return;
    const doc = shell.ownerDocument;
    let active = true;
    let pending = false;
    let lastNarrow: boolean | undefined;
    if (isPageHidden(doc)) {
      pending = true;
    } else {
      const initialWidth = paneRoom(shell).width;
      if (initialWidth > 0) {
        lastNarrow = !sessionInfoFits(initialWidth);
        setNarrow(lastNarrow);
      }
    }
    const prepareNarrow = (): (() => void) | undefined => {
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const width = paneRoom(shell).width;
      if (width <= 0) return;
      const next = !sessionInfoFits(width);
      if (next === lastNarrow) return;
      return () => {
        if (!active) return;
        flushSync(() => {
          lastNarrow = next;
          setNarrow(next);
        });
      };
    };
    const stopResize = observeElementResize(shell, prepareNarrow);
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active || hidden || !pending) return;
      pending = false;
      prepareNarrow()?.();
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      stopResize();
    };
  }, [shell, live, beside]);
  return narrow;
}

/// The header toggle and Session Info for the chat's pane. `on` is Debug Settings
/// `agent.sessionInfo`; off, neither exists and the App shows its summary card.
export function useSessionInfo({
  snapshot,
  machineName,
  repository,
  cloudRepositoryAvailable,
  shell,
  grants,
  onOpenOutput,
  onOpenSourceFile,
  onRemoveFolder,
  onOpenUrl,
  onOpenImage,
  readPromptImage,
  onOpenDocument,
  processes: registry,
  onStopProcess,
  subagents,
  sessions,
  onSetRunningLimit,
  workflows,
  onOpenFolder,
  readChanges,
  onOpenChanges,
  onSaveEnvironment,
  onShowCall,
  onShowTurn,
  subagent,
  split = false,
  covered = false,
  onUncover,
  onBeforeOpen,
  beside,
  wide = false,
  onReconnectMcp,
  remoteControl,
  cloud,
  onCompact,
  onViewPrompt,
  onOpenChat,
  onShowUsage,
  onRender,
  modelControls,
}: {
  snapshot: AcpmuxSnapshot;
  /// A view replaces the chat in the pane (App.tsx: a turn's diff, the event Inspector):
  /// the panel steps aside, keeping its open state, and returns when the view closes.
  covered?: boolean;
  /// Closes that view; opening Session Info (toggle, palette, running line count) first restores the chat.
  onUncover?: () => void;
  /// Clears a competing full-height view before any Session Info entry point opens it.
  onBeforeOpen?: () => void;
  /// The side panel beside the chat, changing as it opens or closes (App.tsx `artifact.opened`);
  /// room is measured without it.
  beside?: unknown;
  /// The chat shows a handoff review's form, wider than the transcript column (App.tsx): overlap is
  /// measured against the form. It never pushes.
  wide?: boolean;
  /// This Mac's name from the handshake, for a local chat.
  machineName?: string;
  /// The chat folder's GitHub repository (`git.githubRepository`), `owner/name`.
  repository?: string;
  /// Native says whether this pane has an authenticated Cloud repository route.
  cloudRepositoryAvailable?: boolean;
  /// The pane's shell, measured to float or push.
  shell?: HTMLElement | null;
  /// Grants to the chat (folder trust, chat-wide allowance), each revocable in Environment.
  grants?: readonly AccessGrant[];
  /// Opens a file's diff (App.tsx openOutput).
  onOpenOutput?: (path: string) => void;
  onOpenSourceFile?: (path: string) => unknown;
  onRemoveFolder?: (path: string) => Promise<unknown> | unknown;
  /// Opens a URL in the browser beside the chat (a server port, a pull request).
  onOpenUrl?: (url: string) => void;
  onOpenImage?: (src: string, alt: string, path?: string) => void;
  /// A pasted image's bytes by id, for its Sources row (direct.ts `promptImage`).
  readPromptImage?: (id: string) => Promise<string | undefined>;
  /// Opens a chat-produced document in the side panel (App.tsx openArtifact).
  onOpenDocument?: (artifact: Artifact) => void;
  /// The App's acpmux background-process registry (App.tsx `processRegistry`), shared with the
  /// running line and summary card so it is listed once.
  processes?: ProcessRegistry;
  /// `_acpmux/process/kill`.
  onStopProcess?: (id: string) => Promise<unknown>;
  subagents?: {
    views: Record<string, AcpmuxRow[]> | undefined;
    /// Tool calls the chat's open asks concern (SubagentStatusList.tsx `pendingToolCalls`).
    asks: ReadonlySet<string>;
    onOpen: (id: string) => void;
    /// Resume on a stopped subagent's line (subagents/ResumeControl.tsx): the chat's `resumeAgent`.
    resume?: ResumeActions;
  };
  /// Chats this chat's agent started (App.tsx `childSessions`), and how one opens.
  sessions?: { list: readonly StartedSession[]; onOpen: (sessionId: string) => void };
  /// `_acpmux/subsession/limits` (direct.ts setRunningLimit): `sessionId`'s running limit.
  onSetRunningLimit?: (sessionId: string, maxRunning: number | null, from?: number) => Promise<unknown>;
  /// The chat's Claude workflows (Labs, App.tsx `workflows`), in Background tasks (WorkflowTasks.tsx).
  workflows?: {
    list: readonly WorkflowSummary[];
    onStop?: (id: string) => Promise<unknown>;
    onOpenAgent?: (agent: WorkflowAgent) => void;
  };
  /// Opens one of the chat's folders in the Files tree beside the chat (local chats).
  onOpenFolder?: (path: string) => void;
  /// Reads git changes for Environment's Changes row (changeCounts.ts); `onOpenChanges` opens the diff beside the chat.
  readChanges?: ReadChanges;
  onOpenChanges?: () => void;
  /// Saves the chat's machine and folder as an environment (`environment.save`).
  onSaveEnvironment?: () => Promise<unknown>;
  /// Shows the Bash call that started a background command (App.tsx `showToolRow`).
  onShowCall?: (toolCallId: string) => boolean;
  onShowTurn?: (turnId: string) => void;
  /// The subagent whose view the pane shows: Session Info lists its things, not the chat's.
  subagent?: SubagentScope;
  /// The pane opened beside another chat (subagent pane, started chat): its Session Info is its own
  /// and starts closed (sessionInfoState.ts `sessionInfoPaneKey`).
  split?: boolean;
  /// Reconnects a failed MCP server by name (`_acpmux/mcp/reconnect`).
  onReconnectMcp?: (server: string) => Promise<unknown>;
  /// Environment's Remote Control switch (App.tsx, remoteControl.ts): absent, no row.
  remoteControl?: { on: boolean; set: (on: boolean) => void };
  /// Environment's cloud controls (hybrid/HybridMounts.tsx), in Remote Control's place.
  cloud?: SessionInfoCloudControl;
  /// Sends the agent `/compact` (Context's and Usage's Compact); unset where unreachable.
  onCompact?: () => void;
  /// Context's View Prompt: opens context/ContextScreen.tsx; unset when acpmux gives no prompt text.
  onViewPrompt?: () => void;
  /// Opens any chat acpmux lists, this Mac's or a peer's (Usage's rows).
  onOpenChat?: (sessionId: string) => void;
  /// Asks acpmux for every listed chat's usage (`_acpmux/sessions` `usage: true`) each time the panel
  /// shows; otherwise Usage lists the last read or nothing.
  onShowUsage?: () => void;
  /// Test-only render probe for the transcript scroll isolation regression test.
  onRender?: () => void;
  /// Model, mode and effort controls rendered with Session Info for this chat.
  modelControls?: ReactNode;
}): {
  on: boolean;
  /// The panel shows (on, open, not stepped aside): a card under it keeps no room beside the chat
  /// (App.tsx, computer use live preview).
  shown?: boolean;
  button?: ReactNode;
  panel?: ReactNode;
  // The native command palette shares the header's visibility and uncover behavior.
  toggle?: () => void;
  // Opens Session Info with `section` unfolded (running line counts: App.tsx).
  reveal?: (section: SessionInfoSectionId) => void;
} {
  const t = useT();
  const { sessionInfo: on, pullRequest, lit } = useHeaderState();
  // State is per chat: a relaunched pane shows Session Info as left, and other panes' toggles never
  // reach it (sessionInfoState.ts). Read from the first frame (`useSessionInfoOpen(paneSession)`),
  // before the bind, and keyed by chat, so a switched pane shows that chat's state at once.
  const paneSession = sessionInfoPaneKey(snapshot.sessionId ?? snapshot.summary?.sessionId, split);
  useLayoutEffect(() => bindSessionInfoPane(paneSession), [paneSession]);
  // Open alone: width and folds belong to the panel (SessionInfoPresence), so a drag or fold
  // doesn't redraw the chat pane.
  const open = useSessionInfoOpen(paneSession);
  // Closed for now (not remembered): an output's diff split left no room beside the chat.
  const paneSessionRef = useRef(paneSession);
  const [suppressedFor, setSuppressedFor] = useState<{ session: string | undefined } | undefined>(undefined);
  const suppressed = suppressedFor !== undefined && suppressedFor.session === paneSession;
  const suppress = useCallback(() => setSuppressedFor({ session: paneSessionRef.current }), []);
  // The person opened it in this pane (toggle, running line count, palette), not merely saved state:
  // a popover shows only then (SessionInfoPresence). Per chat: a switched pane starts unasked and
  // unsuppressed, so saved open state never pops over it.
  const [askedFor, setAskedFor] = useState<{ session: string | undefined } | undefined>(undefined);
  const asked = askedFor !== undefined && askedFor.session === paneSession;
  useLayoutEffect(() => {
    paneSessionRef.current = paneSession;
    if (askedFor !== undefined && askedFor.session !== paneSession) {
      setAskedFor((current) => (current !== undefined && current.session !== paneSession ? undefined : current));
    }
    if (suppressedFor !== undefined && suppressedFor.session !== paneSession) {
      setSuppressedFor((current) => (current !== undefined && current.session !== paneSession ? undefined : current));
    }
  }, [paneSession, askedFor, suppressedFor]);
  // Aside while what one of its rows opened shows (stepAside.ts): the folder, Changes, an output.
  const stepAside = useStepAside(lit, shell);
  const backFromAside = stepAside.cancel;
  // A subagent shown in place (no pane of its own): the panel follows it.
  const scopeId = subagent?.agent.id;
  useEffect(() => backFromAside(), [scopeId, backFromAside]);
  // Lucas, 2026-11-06: "In a narrow layout: it becomes a popover and starts closed." (Every new chat
  // starts closed since Leo, 2026-11-07: sessionInfoState.ts.) A pane lacking room (sessionInfoFits)
  // holds it closed until the person opens it (`asked`), then it is a popover (SessionInfoPresence).
  // One showing as the pane narrows stays, as a popover.
  // A resize never opens it (Leo, 2026-11-10: "It's the resizing of the window itself, potentially...
  // Like the size of the window itself being resized or whatever. Maybe making a new workspace."):
  // once held closed (`held`) it stays closed when room returns, and `suppressed` (popover click-away,
  // Find's bar, diff split) keeps it aside at any width. Only the person brings it back (`asked`).
  // A resize never closes a shown one; if Find's bar lacks room, the bar steps aside. The saved open
  // choice is untouched.
  // Inline (Settings placement `inline`) it is a band atop the transcript: any pane holds it.
  const inline = inlines(useChatDisplay().sessionInfo);
  const measuredNarrow = useNarrowPane(shell, on && !inline, beside);
  const narrow = inline ? false : measuredNarrow;
  const roomyShown = sessionInfoShown({ on, open, suppressed: suppressed || stepAside.aside, covered });
  const [narrowWas, setNarrowWas] = useState(narrow);
  // Chats this pane held closed, kept while the page lives, so switching chats and back doesn't
  // restore a held panel. The person's open (`ask`) releases it.
  const [heldChats, setHeldChats] = useState<ReadonlySet<string>>(NO_HELD_CHATS);
  const heldKey = paneSession ?? "";
  const held = heldChats.has(heldKey);
  // Shown at a width: asked for, or saved open with room and not held.
  const shownAt = (isNarrow: boolean | undefined) => roomyShown && (asked || (!isNarrow && !held));
  // Narrowed while showing: it stays (the first measure is a start, not a narrowing). One held
  // closed isn't showing, so narrowing again leaves it closed.
  const keeps = narrow === true && narrowWas === false && shownAt(false);
  if (narrowWas !== narrow) {
    setNarrowWas(narrow);
    if (keeps) setAskedFor({ session: paneSession });
  }
  // Held only where it would show: not when aside for a row's view, covered, closed, or kept on narrowing.
  if (narrow && !asked && !keeps && !held && roomyShown) setHeldChats(new Set(heldChats).add(heldKey));
  const shown = shownAt(narrow);
  // The person opens it here (toggle, palette, running line count).
  const ask = useCallback(() => {
    setAskedFor({ session: paneSessionRef.current });
    setHeldChats((chats) => {
      if (!chats.has(heldKey)) return chats;
      const next = new Set(chats);
      next.delete(heldKey);
      return next;
    });
  }, [heldKey, setHeldChats]);
  // The row lists the panel reads, and its other props, stay the same value while they hold the same
  // things, so the memoized panel (SessionInfoPresence) renders on change, not every pane render
  // (bench/delta-renders.bench.ts).
  const lists = useSessionInfoLists({
    drawn: shown,
    snapshot,
    scope: subagent,
    repository,
    views: subagents?.views,
    registry,
    showsCalls: !!onShowCall,
  });
  const panelSnapshot = usePanelSnapshot(snapshot, lists.rows);
  const steadyGrants = useStableProps({ grants }).grants;
  const openSubagent = useStableCallback(subagents?.onOpen);
  const subagentViews = subagents?.views;
  const subagentAsks = subagents?.asks;
  // Resume keeps one identity across capability changes (the chat remakes `resumeAgent` with its turn
  // actions), so the panel draws only when its props change.
  const resumeAgent = useStableCallback(subagents?.resume?.resumeAgent);
  const resumeCapabilities = subagents?.resume?.retryCapabilities;
  const steadySubagents = useMemo(
    () =>
      subagentAsks && openSubagent
        ? {
            views: subagentViews,
            asks: subagentAsks,
            onOpen: openSubagent,
            ...(resumeAgent && { resume: { resumeAgent, retryCapabilities: resumeCapabilities } }),
          }
        : undefined,
    [subagentViews, subagentAsks, openSubagent, resumeAgent, resumeCapabilities],
  );
  // The section a running line's count asked for, scrolled to once drawn.
  const [revealed, setRevealed] = useState<{ section: SessionInfoSectionId; at: number }>();
  const clearRevealed = useCallback(() => setRevealed(undefined), []);
  const openedOutputAt = useRef(0);
  const stableOnOpenOutput = useStableCallback(onOpenOutput);
  const stableOnOpenSourceFile = useStableCallback(onOpenSourceFile);
  const stableOnRemoveFolder = useStableCallback(onRemoveFolder);
  const stableOnOpenUrl = useStableCallback(onOpenUrl);
  const stableOnOpenImage = useStableCallback(onOpenImage);
  const stableReadPromptImage = useStableCallback(readPromptImage);
  const stableOnOpenDocument = useStableCallback(onOpenDocument);
  const stableOnOpenFolder = useStableCallback(onOpenFolder);
  const stableOnOpenChanges = useStableCallback(onOpenChanges);
  const stableOnSaveEnvironment = useStableCallback(onSaveEnvironment);
  const stableOnReconnectMcp = useStableCallback(onReconnectMcp);
  const stableOnCompact = useStableCallback(onCompact);
  const stableOnViewPrompt = useStableCallback(onViewPrompt);
  const stableOnOpenChat = useStableCallback(onOpenChat);
  const stableOnShowUsage = useStableCallback(onShowUsage);
  const stableOnShowCall = useStableCallback(onShowCall);
  const stableOnShowTurn = useStableCallback(onShowTurn);
  const stableOnStopProcess = useStableCallback(onStopProcess);
  const openOutput = useMemo(
    () =>
      stableOnOpenOutput
        ? (path: string) => {
            openedOutputAt.current = Date.now();
            stableOnOpenOutput(path);
          }
        : undefined,
    [stableOnOpenOutput],
  );
  const label = t("sessionInfo.title");
  // Opening while a view covers the chat closes that view first. The palette's opener outlives a
  // render, so it reads the latest from a ref.
  const bringBack = covered ? onUncover : undefined;
  const uncover = useRef(bringBack);
  useLayoutEffect(() => {
    uncover.current = bringBack;
  }, [bringBack]);
  const parked = useContext(ChatViewParked);
  useEffect(() => {
    if (!on || parked) return;
    return registerPicker(label, () => {
      onBeforeOpen?.();
      uncover.current?.();
      setSuppressedFor(undefined);
      backFromAside();
      ask();
      setSessionInfoOpen(true);
    });
  }, [on, parked, label, onBeforeOpen, backFromAside, ask]);
  // Esc closes it while the keyboard is in it or on its toggle (not in a text field), before page
  // popups (they listen on the window, after the document). Elsewhere Esc keeps its meaning: with
  // nothing focused and a turn running, the composer's double press stops the turn (escapeStop.ts),
  // which a claimed Esc would never reach. Open popovers, menus and dialogs take Esc first.
  useEffect(() => {
    if (!shown) return;
    const escape = (event: KeyboardEvent) => {
      if (
        event.key !== "Escape" ||
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey
      )
        return;
      const focus = document.activeElement;
      if (!(focus instanceof HTMLElement) || !focus.closest(`aside.acpmux-session-info, ${SESSION_INFO_TOGGLE}`))
        return;
      if (focus.closest("input, textarea, select, [contenteditable]:not([contenteditable=false])")) return;
      if (
        document.querySelector(
          'dialog[open], [role="dialog"], [role="alertdialog"], [role="menu"], [role="listbox"], .ui-popup',
        )
      )
        return;
      event.preventDefault();
      closeSessionInfo();
    };
    document.addEventListener("keydown", escape);
    return () => document.removeEventListener("keydown", escape);
  }, [shown]);
  if (!on) return { on: false };
  const toggle = () => {
    if (shown) setSessionInfoOpen(false);
    else {
      onBeforeOpen?.();
      bringBack?.();
      setSuppressedFor(undefined);
      backFromAside();
      ask();
      setSessionInfoOpen(true);
    }
  };
  const reveal = (section: SessionInfoSectionId) => {
    onBeforeOpen?.();
    bringBack?.();
    setSuppressedFor(undefined);
    backFromAside();
    ask();
    setSessionInfoSection(section, true);
    setSessionInfoOpen(true);
    setRevealed({ section, at: Date.now() });
  };
  return {
    on: true,
    shown,
    toggle,
    reveal,
    button: <PanelToggle className="acpmux-session-info-toggle" label={label} shown={shown} onToggle={toggle} />,
    panel: (
      <SessionInfoPresence
        key={paneSession ?? ""}
        chat={paneSession}
        shown={shown}
        snapshot={panelSnapshot}
        lists={lists}
        pullRequest={pullRequest}
        machineName={machineName}
        repository={repository}
        cloudRepositoryAvailable={cloudRepositoryAvailable}
        shell={shell}
        grants={steadyGrants}
        beside={beside}
        wide={wide}
        openedOutputAt={openedOutputAt}
        asked={asked}
        onSuppress={suppress}
        onStepAside={stepAside.step}
        onStepBack={backFromAside}
        registry={registry}
        subagents={steadySubagents}
        sessions={sessions}
        onSetRunningLimit={onSetRunningLimit}
        workflows={workflows}
        revealed={revealed}
        onRevealed={clearRevealed}
        onStopProcess={stableOnStopProcess}
        onOpenSourceFile={subagent?.agent.host ? undefined : stableOnOpenSourceFile}
        onRemoveFolder={subagent?.agent.host ? undefined : stableOnRemoveFolder}
        onOpenOutput={openOutput}
        onOpenUrl={stableOnOpenUrl}
        onOpenImage={stableOnOpenImage}
        // A subagent's prompt images live in its own chat, out of this reader's reach.
        readPromptImage={subagent ? undefined : stableReadPromptImage}
        onOpenFolder={stableOnOpenFolder}
        readChanges={subagent ? undefined : readChanges}
        onOpenChanges={subagent ? undefined : stableOnOpenChanges}
        onSaveEnvironment={stableOnSaveEnvironment}
        onReconnectMcp={stableOnReconnectMcp}
        remoteControl={remoteControl}
        cloud={cloud}
        onCompact={stableOnCompact}
        onViewPrompt={stableOnViewPrompt}
        onOpenChat={stableOnOpenChat}
        onShowUsage={stableOnShowUsage}
        onRender={onRender}
        onOpenDocument={stableOnOpenDocument}
        onShowCall={stableOnShowCall}
        onShowTurn={stableOnShowTurn}
        modelControls={subagent ? undefined : modelControls}
        scope={subagent}
      />
    ),
  };
}

/// What Session Info lists of the rows, each kept while it holds the same things (sameValue.ts).
/// Read as the pane renders (useSessionInfo), since snapshots are new objects every update, so the
/// memoized panel (SessionInfoPresence) renders only on change. Read while `drawn`; hidden, the last
/// reading stands so a panel playing out keeps what it showed.
export type SessionInfoLists = {
  readonly summary: AcpmuxSnapshot["summary"];
  readonly made: SessionSummary | undefined;
  readonly links: readonly OutputLink[];
  /// Pull requests, issues and commits the chat produced (producedLinks.ts).
  readonly produced: readonly ProducedLink[];
  readonly outputFiles: OutputFile[];
  readonly artifacts: number;
  readonly documents: readonly OutputArtifact[];
  readonly agents: readonly Subagent[];
  readonly transcriptTasks: ReturnType<typeof withChatEnds> | undefined;
  readonly processes: readonly SessionInfoProcess[] | undefined;
  readonly toolCalls: ReadonlySet<string> | undefined;
  /// The rows the sections read for the chat's gallery (`SessionInfoSections` `rows`).
  readonly rows: readonly AcpmuxRow[];
  readonly rowCount: number;
};

function useSessionInfoLists({
  drawn,
  snapshot,
  scope,
  repository,
  views,
  registry,
  showsCalls,
}: {
  drawn: boolean;
  snapshot: AcpmuxSnapshot;
  scope?: SubagentScope;
  repository?: string;
  views: Record<string, AcpmuxRow[]> | undefined;
  registry?: ProcessRegistry;
  /// A task row's Show call is offered (`onShowCall`).
  showsCalls: boolean;
}): SessionInfoLists {
  const rows = scope?.rows ?? snapshot.rows;
  const scopedAgent = scope?.agent;
  const summary = useSameValue(
    useMemo(
      () => (drawn && scopedAgent ? subagentSummary(snapshot.summary, scopedAgent, rows) : snapshot.summary),
      [drawn, scopedAgent, snapshot.summary, rows],
    ),
  );
  const made = useSameValue(
    useMemo(
      () => (drawn ? sessionSummary(rows, repository ?? null, summary?.cwd) : undefined),
      [drawn, rows, repository, summary?.cwd],
    ),
  );
  const links = useSameValue(useMemo(() => (drawn ? outputLinks(rows) : []), [drawn, rows]));
  // Pull requests, issues and commits produced (producedLinks.ts), kept while the same, so a streamed
  // token draws no section.
  const produced = useSameValue(
    useMemo(() => (drawn ? producedLinks(rows, repository) : NO_PRODUCED), [drawn, rows, repository]),
  );
  // What the chat made for the person (chatOutputs.ts), kept while the same files, so sections needn't
  // read rows.
  const outputFiles = useSameValue(
    useMemo(() => (drawn ? chatOutputs(rows, summary?.cwd) : NO_OUTPUT_FILES), [drawn, rows, summary?.cwd]),
  );
  // The chat's gallery, kept while its items match (sameValue: kind, key, source, render call), so a
  // replaced image or render at the same count is new, and an unrelated streamed token isn't.
  // chatGallery keeps each unchanged row's images and calls (its WeakMaps).
  const gallery = useSameValue(useMemo(() => (drawn ? chatGallery(rows) : NO_GALLERY), [drawn, rows]));
  const artifacts = gallery.length;
  const documents = useSameValue(useMemo(() => (drawn ? outputArtifacts(rows) : []), [drawn, rows]));
  const scopedAgents = scope?.agents;
  const agents = useSameValue(
    useMemo(
      () => (drawn ? (scopedAgents ?? [...subagentsIn(rows, views).values()]) : []),
      [drawn, scopedAgents, rows, views],
    ),
  );
  const chatRows = snapshot.rows;
  const transcriptTasks = useSameValue(
    useMemo(
      () => (scope && made ? withChatEnds(made.backgroundTasks, chatRows) : made?.backgroundTasks),
      [scope, made, chatRows],
    ),
  );
  const allProcesses = registry?.processes;
  const processes = useSameValue(
    useMemo(
      () => (drawn && scope && allProcesses ? subagentProcesses(allProcesses, rows) : allProcesses),
      [drawn, scope, allProcesses, rows],
    ),
  );
  // Tool calls the transcript holds, for a task row's Show call where the terminal can't open here,
  // and for a wakeup or cron job on any chat: read here so added calls reach the sections, kept while
  // the same. A local chat with nothing scheduled opens terminals instead and reads none.
  const readsCalls = showsCalls && (!opensProcessTerminal(summary) || (made?.scheduled?.length ?? 0) > 0);
  const toolCalls = useSameValue(
    useMemo(() => (drawn && readsCalls ? toolCallIds(rows) : undefined), [drawn, readsCalls, rows]),
  );
  // Rows the sections read for the gallery (`gallery`), whether it has any, and the tool calls they
  // show where `toolCalls` isn't read: the same until rows appear or vanish, a gallery item or what it
  // made changes (a replaced image or render at the same count too: review of cmux#37907 at 6c29ca42,
  // P1), a turn starts or ends, or the panel lists another agent. Not per streamed token or added row:
  // a call making nothing shown draws nothing (Outputs reads `outputFiles`, Tasks `toolCalls`).
  // Another chat's rows are always new: the panel outlives a switch, and B must never show A's images.
  const chat = snapshot.sessionId;
  const listing = scope?.agent.id;
  const working = snapshot.isWorking;
  const any = rows.length > 0;
  const galleryRows = useRef({ rows, chat, any, gallery, listing, working, outputFiles, toolCalls });
  // Read and written through useKept (keptValue.ts): a ref read during render keeps this hook out of
  // the React Compiler.
  const sectionRows = useKept(galleryRows, (last) =>
    last.chat !== chat ||
    last.any !== any ||
    last.gallery !== gallery ||
    last.listing !== listing ||
    last.working !== working ||
    last.outputFiles !== outputFiles ||
    last.toolCalls !== toolCalls
      ? { rows, chat, any, gallery, listing, working, outputFiles, toolCalls }
      : last,
  ).rows;
  const rowCount = rows.length;
  const lists = useMemo<SessionInfoLists>(
    () => ({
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
    }),
    [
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
      sectionRows,
      rowCount,
    ],
  );
  const held = useRef(lists);
  return useKept(held, (last) => (drawn ? lists : last));
}

/// The snapshot the panel reads: `rows` replaced by the sections' rows (useSessionInfoLists), and
/// the last one given while every other field is the same object. The client keeps unchanged field
/// objects (direct.ts), so a command-output update changing only rows hands the same snapshot.
function usePanelSnapshot(snapshot: AcpmuxSnapshot, rows: readonly AcpmuxRow[]): AcpmuxSnapshot {
  const held = useRef<{ source: AcpmuxSnapshot; value: AcpmuxSnapshot } | undefined>(undefined);
  // Read and written through useKept (keptValue.ts), as useSessionInfoLists's.
  return useKept(held, (before) =>
    before && before.value.rows === rows && sameButRows(before.source, snapshot)
      ? before
      : { source: snapshot, value: rows === snapshot.rows ? snapshot : { ...snapshot, rows: rows as AcpmuxRow[] } },
  )!.value;
}

/// Every own field of the two snapshots is the same object, except `rows`.
function sameButRows(previous: AcpmuxSnapshot, next: AcpmuxSnapshot): boolean {
  if (previous === next) return true;
  const before = previous as unknown as Record<string, unknown>;
  const after = next as unknown as Record<string, unknown>;
  let afterCount = 0;
  for (const key in after) {
    if (!Object.hasOwn(after, key)) continue;
    afterCount += 1;
    if (key === "rows") continue;
    if (!Object.hasOwn(before, key)) return false;
    if (!Object.is(before[key], after[key]) && !(key === "connection" && sameLink(before[key], after[key]))) {
      return false;
    }
  }
  let beforeCount = 0;
  for (const key in before) {
    if (Object.hasOwn(before, key)) beforeCount += 1;
  }
  return afterCount === beforeCount;
}

/// Closes Session Info from Esc and focuses its header toggle, so focus isn't dropped on the page.
/// Over an in-place diff the header and toggle are hidden, so the page gets focus.
const closeSessionInfo = () => {
  document.querySelector<HTMLElement>(SESSION_INFO_TOGGLE)?.focus({ preventScroll: true });
  setSessionInfoOpen(false);
};

/// No chat held closed yet (a stable value).
const NO_HELD_CHATS: ReadonlySet<string> = new Set();

/// No files made (stable, so the sections' memo holds).
const NO_OUTPUT_FILES: ReturnType<typeof chatOutputs> = [];
/// No gallery items (stable, so gallery rows hold while the panel is hidden).
const NO_GALLERY: readonly GalleryItem[] = [];
/// Stable empty value so section memos hold.
const NO_PRODUCED: readonly ProducedLink[] = [];
