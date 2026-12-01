import React, { useEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { useEscapeCloses } from "../../../ui/escapeDismiss";
import { useSeeThroughBlur } from "../../../ui/glass/seeThroughBlur";
import { chatUnderGlass, summaryGlass } from "../../../chat/transcript/chatUnderGlass";
import { usePresence } from "../../../ui/presence";
import { SplitEdge } from "../../../ui/SplitEdge";
import { useT } from "../../../chat/transcript/i18n";
import { Icon } from "../../../chat/transcript/icons/Icon";
import type { AcpmuxRow } from "../../../chat/transcript/model";
import type { StartedSession } from "../../../chat/transcript/started/startedSessions";
import { subagentsIn } from "../../../chat/transcript/subagents/subagentRows";
import { GalleryDialog } from "./GalleryDialog";
import { chatGallery } from "./chatGallery";
import { useScrollEdges } from "../../../chat/transcript/summary/scrollEdges";
import { sessionSummary } from "../../../chat/transcript/summary/sessionSummary";
import type { SubsessionRow } from "../../../chat/transcript/subagents/subsessions";
import { SubagentStatusList } from "./SubagentStatusList";
import { CountLine } from "../../../chat/transcript/summary/LiveCount";
import { SUBSESSION_STATUS, subagentStatus, waitingSubagents } from "../../../chat/transcript/summary/subagentStatusListModel";
import { sessionStatus } from "../../../chat/transcript/session-info/childSessionRowsModel";
import { orderedCountParts } from "../../../chat/transcript/session-info/subagentsSectionModel";
import { sessionRetry } from "../../../chat/transcript/subagents/retryState";
import { SubagentsTab } from "./SubagentsTab";
import type { ResumeActions } from "../../../chat/transcript/subagents/ResumeControl";
import { startedChatsOutsideSubsessions } from "./startedChatsOutsideSubsessions";
import { SummaryBody, type SummaryChanges } from "./SummaryBody";
import type { ChatToolsControl } from "./SourcesAddMenu";
import type { SummaryCardControl } from "./cardState";
import { backgroundCommands } from "../../../chat/transcript/session-info/processes";
import type { SummaryBackgroundTask } from "../../../chat/transcript/summary/sessionSummary";
import type { ProcessRegistry } from "../../../chat/transcript/session-info/processes";
import type { WorkflowActions } from "./WorkflowSummary";
import type { WorkflowSummary } from "../../../chat/transcript/summary/workflow";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import type { ComponentProps } from "react";
import type { WorkflowCapacitySignal } from "../../../chat/transcript/summary/foldWorkflows";

const NO_SESSIONS: readonly StartedSession[] = [];
const NO_TASKS: readonly SummaryBackgroundTask[] = [];
const NO_REGISTRY: ProcessRegistry = { processes: [], listed: false };

const NO_SUBSESSIONS: readonly SubsessionRow[] = [];

function SummaryTabLabel({ label }: { label: string }) {
  return (
    <span className="acpmux-summary-tab__text">
      <span>{label}</span>
      <span className="acpmux-summary-tab__measure" aria-hidden="true">
        {label}
      </span>
    </span>
  );
}

/// What the chat has produced so far. A wide pane reserves a quiet right column; a narrow pane uses a popover dismissed by outside click or Escape. Neither has a title row; both start with Environment.
/// The summary is read from the transcript only while the card is open.
/// A subagent row shows that subagent (`subagents.onOpen`). The Subagents title opens a Subagents tab beside Summary (SubagentsTab.tsx); its close button returns to Summary.
/// Background commands (`background`, registry merged with transcript, backgroundWork.ts) show as task cards with state and Stop; started chats (`sessions`) stay under Subagents. Header counts include running ones.
export function SummaryCard({
  card,
  environment,
  rows,
  cwd,
  onOpenOutput,
  onOpenImage,
  changes,
  onOpenChanges,
  subagents,
  subsessions,
  onAttach,
  background,
  sessions,
  tools,
  workflow,
  workflowActions,
  workflows,
  workflowActionsFor,
  workflowCapacity,
  onOpenSessionInfo,
}: {
  card: SummaryCardControl;
  environment?: ComponentProps<typeof EnvironmentSection>;
  rows: readonly AcpmuxRow[];
  /// The chat's project folder; Outputs excludes files outside it.
  cwd?: string;
  onOpenOutput?: (path: string) => void;
  onOpenImage?: (src: string, alt: string, path?: string) => void;
  /// The last file-editing turn's counts and files; Changes rows open its diff or a file's.
  changes?: SummaryChanges;
  onOpenChanges?: (path?: string) => void;
  subagents: {
    /// The snapshot's `subagentViews`, for nested subagents.
    views: Record<string, AcpmuxRow[]> | undefined;
    /// The subagent this pane shows, if any.
    current: string | undefined;
    /// Tool calls the chat's open asks are about (SubagentStatusList.tsx `pendingToolCalls`).
    asks: ReadonlySet<string>;
    onOpen: (id: string) => void;
    /// Whether new subagents open in their own panes, and its switch; none where no pane opens.
    autoOpen?: { on: boolean; set: (on: boolean) => void };
    /// Resume on a stopped subagent's row (subagents/ResumeControl.tsx); none if the chat can't.
    resume?: ResumeActions;
  };
  /// Sub-sessions (subagents/subsessions.ts `subsessionRows`), listed after subagents; a row opens that chat beside this one.
  subsessions?: { rows: readonly SubsessionRow[]; onOpen: (sessionId: string) => void };
  /// Sources' + (Attach files or folders), for a chat on this computer.
  onAttach?: () => void;
  /// Background commands: registry records, still-running transcript tasks (for the folded header, which reads no summary), and Stop (`_acpmux/process/kill`).
  background?: ProcessRegistry & {
    running: readonly SummaryBackgroundTask[];
    onStop?: (processId: string) => Promise<unknown>;
  };
  /// The chats this chat's agent started, and how one opens.
  sessions?: { list: readonly StartedSession[]; onOpen: (sessionId: string) => void };
  /// Sources' Use tools: the chat's tools, where acpmux can change them (cx-thur3).
  tools?: ChatToolsControl;
  /// Labs-only workflow data from the optional acpmux adapter.
  workflow?: WorkflowSummary;
  workflowActions?: WorkflowActions;
  workflows?: readonly WorkflowSummary[];
  workflowActionsFor?: (workflow: WorkflowSummary) => WorkflowActions;
  workflowCapacity?: WorkflowCapacitySignal;
  /// Opens a complete Session Info section beside the chat.
  onOpenSessionInfo?: (section: "subagents" | "tasks") => void;
}) {
  const t = useT();
  const [gallery, setGallery] = useState(false);
  /// Subagents tab: absent until its title opens it, then shown or behind Summary.
  const [tab, setTab] = useState<"summary" | "subagents" | undefined>(undefined);
  const shown = card.shown;
  // The card slides in from the pane's right edge and out (ui/presence.ts), keeping its content while leaving. A column/popover switch is caused by pane width, not a click, so it plays nothing: no column redrawing as a popover sliding off over the chat (Leo 2026-10-21: "the animation for opening up and closing a
  // browser on the right side ... especially when you have the chat summary ... it just destroys
  // the overlay").
  const presence = usePresence(shown, "right", { snapOn: card.column });
  const drawn = presence.present;
  const open = drawn && !card.collapsed;
  const views = subagents.views;
  const agents = useMemo(() => (drawn ? [...subagentsIn(rows, views).values()] : []), [drawn, rows, views]);
  const asks = subagents.asks;
  const waiting = useMemo(() => (drawn ? waitingSubagents(asks, views) : new Set<string>()), [drawn, asks, views]);
  const galleryRow = useRef<HTMLElement | null>(null);
  const summary = useMemo(() => (open ? sessionSummary(rows, undefined, cwd) : undefined), [open, rows, cwd]);
  const galleryCount = useMemo(() => (open ? chatGallery(rows).length : 0), [open, rows]);
  const subsessionRows = subsessions?.rows ?? NO_SUBSESSIONS;
  // An open card can hold thousands of started chats and sub-sessions; index IDs once per list change instead of searching per chat.
  const children = useMemo(
    () => (drawn ? startedChatsOutsideSubsessions(sessions?.list ?? NO_SESSIONS, subsessionRows) : NO_SESSIONS),
    [drawn, sessions?.list, subsessionRows],
  );
  const registry = background ?? NO_REGISTRY;
  const running = background?.running ?? NO_TASKS;
  // Open: registry merged with every transcript task; folded: only the running ones.
  const commands = useMemo(
    () => (shown ? backgroundCommands(registry.processes, summary?.backgroundTasks ?? running, registry.listed) : []),
    [shown, registry.processes, registry.listed, summary, running],
  );
  const panel = useRef<HTMLElement>(null);
  // The popover floats over the chat, so in a see-through Chromium page the chat under it blurs (ui/glass/seeThroughBlur.ts), as WebKit's backdrop does (Leo 2026-10-30: "I don't like the non-glassness"). The inline column covers nothing.
  useSeeThroughBlur(panel, drawn && !card.column, chatUnderGlass, summaryGlass);
  const popover = shown && !card.column;
  const edges = useScrollEdges();
  const close = card.close;
  // Closing the Subagents tab refocuses its title; on a folded popover (no title), the fold button, else the card.
  const closeTab = () => {
    flushSync(() => setTab(undefined));
    const card = panel.current;
    (
      card?.querySelector<HTMLElement>(".acpmux-summary-title__button") ??
      card?.querySelector<HTMLElement>(".acpmux-summary-card__fold") ??
      card
    )?.focus();
  };
  // A tab picked on a folded popover opens it.
  const showTab = (next: "summary" | "subagents") => {
    if (!card.column && card.collapsed) card.fold(false);
    setTab(next);
  };
  useEffect(() => {
    if (!popover) return;
    const away = (event: Event) => {
      const target = event.target instanceof Element ? event.target : null;
      if (!target || panel.current?.contains(target)) return;
      // Capture runs before a child menu's outside-press handler; let that layer consume the dismissal. Its trigger is this card's though its popup is portalled.
      if (panel.current?.querySelector('[data-menu][data-popup-open], [aria-haspopup="menu"][aria-expanded="true"]'))
        return;
      // The card's own menus (Sources' +, SourcesAddMenu.tsx) draw in the page's portal, outside it.
      if (target.closest(".acpmux-summary-button, .acpmux-chat-gallery, .acpmux-summary-menu")) return;
      close();
    };
    document.addEventListener("pointerdown", away, true);
    return () => document.removeEventListener("pointerdown", away, true);
  }, [close, popover]);
  // Escape in one of the card's menus closes that menu only.
  useEscapeCloses(
    popover && !gallery,
    () => {
      const button = panel.current?.closest(".acpmux-stage")?.querySelector<HTMLElement>(".acpmux-summary-button");
      card.close();
      button?.focus();
    },
    ".acpmux-summary-menu",
  );
  if (!drawn) {
    // Keep the column's width stable before the first row arrives: removing the invisible rail from the flex row would make the composer jump sideways.
    return card.reserve ? (
      <aside className="acpmux-summary-card acpmux-summary-card--reserve" aria-hidden="true" data-placement="inline">
        {/* Reserves the dragged width too, so the column never changes width when its rows arrive. */}
        <SummaryColumnEdge />
      </aside>
    ) : null;
  }
  const count = (status: string) =>
    agents.filter((agent) => subagentStatus(agent, waiting) === status).length +
    subsessionRows.filter(
      (session) =>
        (sessionRetry(session).kind === "retrying" ? SUBSESSION_STATUS.working : SUBSESSION_STATUS[session.state]) ===
        status,
    ).length;
  // Started chats waiting on the person count with waiting subagents.
  const waitingCount = count("waiting") + children.filter((child) => sessionStatus(child) === "waiting").length;
  const runningCommands = commands.filter((command) => command.state === "running").length;
  // A started chat whose turn runs is a running subagent too.
  const runningCount = count("running") + children.filter((child) => sessionStatus(child) === "running").length;
  // Running shows its mark and number (LiveCount.tsx); waiting keeps its word; a failure follows (shared order).
  const counts = orderedCountParts(
    {
      waiting: waitingCount,
      failed: count("failed"),
      running: runningCount,
      stopped: count("stopped"),
      done: count("done"),
    },
    t,
    { after: { running: [runningCommands > 0 && t("turn.working.commands", { n: runningCommands })] } },
  );
  const title = t("summary.open");
  const foldLabel = card.collapsed ? t("summary.expand") : t("summary.collapse");
  const onSubagents = tab === "subagents";
  const hasSubagents = agents.length > 0 || children.length > 0 || subsessionRows.length > 0;
  // SummaryBody draws its own Subagents fallback only when the list above is off screen.
  const subagentList = hasSubagents || (!card.column && counts.length > 0);
  return (
    <>
      <aside
        {...presence.props}
        ref={(node) => {
          panel.current = node;
          presence.props.ref(node);
        }}
        // The popover floats over the chat, so it uses shared glass (ui/glass/glass.css), not the solid popup surface (Leo 2026-10-30: "I don't like the non-glassness"). The inline column keeps the page color.
        className={card.column ? "acpmux-summary-card" : "ui-glass ui-glass-floats acpmux-summary-card"}
        inert={presence.leaving}
        // ui-allow: script-only focus, the last place closing the Subagents tab can leave focus.
        tabIndex={-1}
        aria-label={title}
        data-placement={card.column ? "inline" : "popover"}
        data-collapsed={!card.column && card.collapsed ? "" : undefined}
      >
        {card.column && <SummaryColumnEdge />}
        {/* No title row in either placement (Leo: "iv easked so many times to not have titling"): the inline
            column keeps a head only for its live counts, so it never draws an empty band. */}
        {(tab || !card.column || counts.length > 0) && (
          <div className="acpmux-summary-card__head">
            {tab && !card.column && (
              // The popover keeps a fold control beside the tabs so a narrow pane can fold it.
              <button
                type="button"
                className="acpmux-summary-card__fold acpmux-summary-card__fold--icon"
                aria-expanded={!card.collapsed}
                aria-label={foldLabel}
                onClick={() => card.fold(!card.collapsed)}
              >
                <Icon name={card.collapsed ? "disclosure.collapsed" : "disclosure.expanded"} size={12} />
              </button>
            )}
            {tab ? (
              // Toggle buttons (aria-pressed), like the gallery's filters: page code carries no raw roles.
              <div className="acpmux-summary-tabs">
                <button
                  type="button"
                  className="acpmux-summary-tab"
                  aria-pressed={!onSubagents}
                  data-selected={onSubagents ? undefined : ""}
                  onClick={() => showTab("summary")}
                >
                  <SummaryTabLabel label={t("summary.title")} />
                </button>
                <span className="acpmux-summary-tab" data-closable="" data-selected={onSubagents ? "" : undefined}>
                  <button
                    type="button"
                    className="acpmux-summary-tab__label"
                    aria-pressed={onSubagents}
                    onClick={() => showTab("subagents")}
                  >
                    <SummaryTabLabel label={t("summary.subagents")} />
                  </button>
                  <button
                    type="button"
                    className="acpmux-summary-tab__close"
                    aria-label={t("summary.subagents.closeTab")}
                    onClick={closeTab}
                  >
                    <Icon name="action.close" size={12} />
                  </button>
                </span>
              </div>
            ) : card.column ? null : (
              <button
                type="button"
                className="acpmux-summary-card__fold acpmux-summary-card__fold--icon"
                aria-expanded={!card.collapsed}
                aria-label={foldLabel}
                onClick={() => card.fold(!card.collapsed)}
              >
                <Icon name={card.collapsed ? "disclosure.collapsed" : "disclosure.expanded"} size={12} />
              </button>
            )}
            {/* The popover has no title row, but folded it keeps the live counts in view (its body, where Subagents
              carries them, is gone). */}
            {!tab && (card.column || card.collapsed) && counts.length > 0 && (
              <span className="acpmux-summary-card__counts">
                <CountLine parts={counts} />
              </span>
            )}
            {!card.column && (
              <button
                type="button"
                className="acpmux-summary-card__close"
                aria-label={t("summary.close")}
                onClick={(event) => {
                  // The button goes with the card: focus moves to the header's summary button.
                  const pane = event.currentTarget.closest(".acpmux-stage");
                  card.close();
                  pane?.querySelector<HTMLElement>(".acpmux-summary-button")?.focus();
                }}
              >
                <Icon name="action.close" size={12} />
              </button>
            )}
          </div>
        )}
        {open && onSubagents && (
          <div className="acpmux-summary-card__body" ref={edges}>
            <section className="acpmux-summary-section" aria-label={t("rail.environment")}>
              <h3 className="acpmux-summary-title">{t("rail.environment")}</h3>
              {environment && <EnvironmentSection {...environment} />}
            </section>
            <SubagentsTab agents={agents} waiting={waiting} onOpen={subagents.onOpen} resume={subagents.resume} />
          </div>
        )}
        {open && !onSubagents && (
          <div className="acpmux-summary-card__body" ref={edges}>
            <section className="acpmux-summary-section" aria-label={t("rail.environment")}>
              <h3 className="acpmux-summary-title">{t("rail.environment")}</h3>
              {environment && <EnvironmentSection {...environment} />}
            </section>
            {/* The subagents, sub-sessions and started chats first: they are what the card follows while a turn runs. */}
            {subagentList && (
              <SubagentStatusList
                agents={agents}
                counts={!card.column ? counts : undefined}
                waiting={waiting}
                current={subagents.current}
                onOpen={subagents.onOpen}
                autoOpen={agents.length > 0 ? subagents.autoOpen : undefined}
                // The tab lists subagents only, so sub-sessions or started chats alone give nothing to show.
                // The popover has no title row; this title is its way into the tab.
                onShowAll={agents.length > 0 ? () => setTab("subagents") : undefined}
                onOpenInPane={onOpenSessionInfo ? () => onOpenSessionInfo("subagents") : undefined}
                subsessions={subsessionRows}
                sessions={children}
                onOpenSession={sessions?.onOpen ?? subsessions?.onOpen}
                stack={agents.length === 0 ? summary?.subagents : undefined}
                resume={subagents.resume}
              />
            )}
            {summary && (
              <SummaryBody
                summary={summary}
                galleryCount={galleryCount}
                onOpenGallery={() => {
                  galleryRow.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
                  setGallery(true);
                }}
                changes={changes}
                onOpenChanges={onOpenChanges}
                subagents={subagentList ? <></> : undefined}
                onOpenOutput={onOpenOutput}
                onAttach={onAttach}
                tools={tools}
                commands={commands}
                onStopCommand={background?.onStop}
                onOpenTasksInPane={onOpenSessionInfo ? () => onOpenSessionInfo("tasks") : undefined}
                workflow={workflow}
                workflowActions={workflowActions}
                workflows={workflows}
                workflowActionsFor={workflowActionsFor}
                workflowCapacity={workflowCapacity}
              />
            )}
          </div>
        )}
      </aside>
      {/* Outside the card: the card's animation transform would hold the gallery's fixed box. */}
      {gallery && (
        <GalleryDialog
          rows={rows}
          onClose={() => {
            setGallery(false);
            // Back to the Outputs row that opened it (not when the image viewer replaces it).
            queueMicrotask(() => galleryRow.current?.focus());
          }}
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
}

/// The inline column's left edge, its divider from the chat: drags like a split (ui/SplitEdge.tsx), setting the column width on the shell, where the header's push reads it.
function SummaryColumnEdge() {
  return (
    <SplitEdge
      side="left"
      property="--acpmux-summary-column-width"
      storageKey="cmux.agentPane.summary.width"
      min={240}
      max={480}
      on="parent"
    />
  );
}
