// Session Info: the right-hand panel of an agent chat, Chief included, opened by the header's
// top-right toggle (Claude Code desktop calls its own the session rail, ChatGPT its pinned
// summary). Leo, 2026-10-20: take the facts Claude Code's panel shows and ChatGPT's subagents row.
// Top to bottom, in three blocks with no box around a section (`RAIL_LAYOUT`):
//
// - Where it runs: the Environment's rows, the machine, the folder, the repository, the branch or
//   worktree (EnvironmentSection); then Context, how much of the context window the chat used, with a
//   bar, open the token counts; then Connectors, the MCP servers its harness loaded, with how many
//   need reconnecting, each failed one with a Reconnect where acpmux reconnects it (ConnectorsSection).
//   Context and Connectors are one row each until opened.
// - What it made: Changes, the pull requests it opened, touched or named, in any repository
//   (ChangesSection); Outputs, the pull requests, issues and commits, files and artifacts it produced
//   (OutputsSection).
// - What it runs: Subagents, each running subagent and started chat on its own line, the ended ones
//   folded into one row: the harness's subagents and the chats its agent started, a Cloud VM's or
//   another machine's included (SubagentsSection); Background tasks, the dev servers it runs first
//   (ServersSection), then its other background commands, the ones only the transcript knows
//   included, and its wakeups (TasksSection).
//
// Open, it takes one of three places by the pane's width (sessionInfoStage; Leo, 2026-11-03: "not
// affecting layout at all -> gradually pushing into the chat layout -> overlay"). Wide, it floats under
// the header's toggle in the pane's right gutter, beside the transcript's centered column, so opening,
// closing or updating it moves nothing. Where that gutter cannot hold it, it pushes into the chat
// gradually: the page keeps only the room the gutter lacks (pushedRoom), so the transcript's column moves
// left, never narrower (pushKeepsColumn). Where a push would narrow the column, and so wrap its lines
// anew, it lies over the chat and stops above the composer, and in a short pane it is a popover instead.
// Settings > Agent Chat > Session Info: Push always pushes wherever its whole room keeps the column.
// It shows only over the chat, where its toggle is: while a view takes the pane in the chat's place
// (a turn's diff in place, the event Inspector) it steps aside and comes back when that view closes,
// and with the side panel open beside the chat it floats in the chat's gutter, never over the
// document (Leo, 2026-10-22: "WHY DOES IT STAY ON IN THESE RANDOM SITUATIONS WITHOUT BEING
// CLOSABLE!?"). Its left edge drags to resize it. Open, width and folds are each pane's own
// (Leo, 2026-10-25: "they should all be individual per pane"), kept under the chat's session
// (sessionInfoState.ts). Debug Settings `agent.sessionInfo` (on by default)
// turns it off, which brings back the summary card it replaces (summary/SummaryCard.tsx). It reads
// only acpmux's common snapshot and the App's header state, never one harness's own fields.
// While the pane shows a subagent's own view, it lists that subagent's things alone, under
// "Subagent · <name>" with a back button (subagentScope.ts, SubagentScopeHeader.tsx).
import {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
  useLayoutEffect,
} from "react";
import { useSeeThroughBlur } from "../../../ui/glass/seeThroughBlur";
import { watchPress } from "../../../ui/pressRelease";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useConnectionQuiet } from "../../../ui/lasting";
import "../../../ui/controls.css";
import { useChatCut } from "./chatCut";
import { chatGlass, chatUnderGlass } from "../chatUnderGlass";
import { type Presence } from "../../../ui/presence";
import { useCountedRender } from "../perfRender";
import { usePaneLanguage, useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { type AcpmuxRow, type AcpmuxSnapshot } from "../model";
import { compactingUsage, type UsageCacheLayout } from "../usageStats";
import { ContextSection } from "./ContextSection";
import { opensProcessTerminal } from "../processTerminal";
import { GalleryDialog } from "../summary/GalleryDialog";
import { useScrollEdges } from "../summary/scrollEdges";
import { type SessionSummary, type SummaryBackgroundTask } from "../summary/sessionSummary";
import type { Artifact } from "../conversation/artifactPreview";
import type { StartedSession } from "../started/startedSessions";
import { ChangesSection } from "./ChangesSection";
import { visibleChanges, type SessionInfoPullRequestStatus } from "./changesSectionModel";
import { ConnectorsSection } from "./ConnectorsSection";
import { summarizeConnectors } from "./connectorState";
import { useIMessage, type IMessageView } from "./imessage";
import { EnvironmentSection, type ProjectRowLook } from "./EnvironmentSection";
import type { SessionInfoCloudControl } from "../hybrid/SessionInfoCloud";

import { SessionInfoSectionList, type SessionInfoCompactLook } from "./SessionInfoGroup";
import { sectionOrder, tuckedSections } from "./sectionOrder";
import { withoutHiddenSections } from "./shownSections";
import { useSessionInfoHiddenSections } from "../chatDisplay";
import { SessionInfoSection } from "./SessionInfoSection";
import { SourcesSection } from "./SourcesSection";
import {
  claimSessionInfoIMessageReveal,
  SESSION_INFO_WIDTH,
  setSessionInfoMore,
  setSessionInfoSection,
  setSessionInfoSourcesAll,
  setSessionInfoWidth,
  useSessionInfoState,
  type SessionInfoSectionId,
  type SessionInfoSections,
} from "./sessionInfoState";
import { OutputsSection } from "./OutputsSection";
import { sessionInfoLists, type SessionInfoProcess } from "./processes";
import type { OutputArtifact } from "./outputsSectionModel";
import { ServersSection } from "./ServersSection";
import { SubagentLimitStepper } from "./SubagentLimitStepper";
import { SubagentCountsMeta, SubagentsSection } from "./SubagentsSection";
import type { ResumeActions } from "../subagents/ResumeControl";
import { sessionStatus } from "./childSessionRowsModel";
import { chatOutputs } from "./chatOutputs";
import { producedLinks, type ProducedLink } from "./producedLinks";
import { openOnGitHub } from "./pullRequestDiff";
import { useMissingPaths } from "../chips/linkStore";
import { TasksSection } from "./TasksSection";
import { AgentSideRows } from "./AgentSideRows";
import type { AgentSideRow } from "./agentSide";
import { attributeCommands } from "../summary/workflowView";
import { WorkflowTasks, type WorkflowAgentRowVariant } from "./WorkflowTasks";
import { UsageSection, type UsageOwnRowLayout } from "./UsageSection";
import { usageMeta } from "./usageSectionModel";
import { AppPanelSection, useAppPanelSections } from "../../../apps/scene/panels";
import type { AcpmuxSessionEntry } from "../sessionList";
import type { WorkflowAgent, WorkflowSummary } from "../summary/workflow";
import type { Subagent } from "../subagents/subagentFold";
import { subagentProgress } from "../subagents/subagentProgress";
import { type UsageEntry } from "./usageEntries";
import type { ChatPlace } from "../chatMachine";
import { samePanelProps } from "./samePanelProps";
import "./sessionInfo.css";
import {
  type SessionInfoPlacement,
  type RailLayout,
  DISMISS_KEEPERS,
  RAIL_LAYOUT,
  SESSION_INFO_TOGGLE,
  toolCallIds,
  openOutputFile,
} from "./sessionInfoModel";
import { tooltipProps } from "../shortcuts";
import { RESIZE_HANDLE_PROPS } from "../../../scrollers";
import { useLiveSummary } from "../liveSummary";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;
/// No extra folders: one shared empty list keeps the section's props identity stable.
const NO_FOLDERS: readonly string[] = [];

/// How long a revealed section stays lit.
const REVEAL_LIT_MS = 1200;

/// The panel frame: width, placement (push beside the chat or overlay in its right gutter), and the left-edge
/// drag handle (double-click resets width). `presence` enters/leaves via the pane's right edge. The main panel
/// has no head or close button: the header toggle and Esc close it (Leo, 2026-10-24: "you still didn't remove
/// the, like, top bit with the closing mark. It doesn't— it's not necessary"), and it steps aside when a view
/// takes the pane. A scoped subagent supplies a title as its breadcrumb. It starts `under` (CSS length, the
/// chat header's height) below the pane's top, default the top.
export function SessionInfoPanel({
  width,
  placement,
  under,
  foot,
  side = 0,
  overlap = 0,
  onDismiss,
  presence,
  onClose,
  title,
  chrome = "close",
  children,
}: {
  width: number;
  placement: SessionInfoPlacement;
  under?: string;
  /// Over the chat's column, the composer's stack height in px: the card stops above it.
  foot?: number;
  /// Popover: a press outside the panel, its toggle, or a menu/popup/dialog it opened hides it until reopened.
  onDismiss?: () => void;
  /// Floating, how far from the pane's right edge the chat ends (side panel width); the panel sits left of it.
  side?: number;
  /// Pushing, how much width and margin lies over the chat's own gutter instead of taking chat room
  /// (SessionInfo.tsx pushedRoom): a negative left margin (sessionInfo.css).
  overlap?: number;
  presence?: Presence;
  /// Own close button, gallery chrome choices only.
  onClose?: () => void;
  /// Head title replacing "Session Info": a subagent's panel names the subagent (SubagentTitle).
  title?: ReactNode;
  /// With `onClose`, gallery chrome choices: floating close, old title row, compact close-only row.
  chrome?: "title" | "close" | "compact-close";
  children: ReactNode;
}) {
  useCountedRender("session-info:panel");
  const t = useT();
  const frame = useRef<HTMLElement | null>(null);
  const drag = useRef<{ right: number } | undefined>(undefined);
  // Resize ends where its press does (pressRelease.ts): pointerup keeps the width; any other end (pointercancel,
  // window blur, move with no button) drops the drag.
  const stopPress = useRef<() => void>(undefined);
  const stopDragVisibility = useRef<(() => void) | undefined>(undefined);
  const cancelDrag = () => {
    stopDragVisibility.current?.();
    stopDragVisibility.current = undefined;
    stopPress.current?.();
    stopPress.current = undefined;
    drag.current = undefined;
    if (frame.current) delete frame.current.dataset.resizing;
  };
  useEffect(
    () => () => {
      stopDragVisibility.current?.();
      stopDragVisibility.current = undefined;
      stopPress.current?.();
    },
    [],
  );
  // Glass only where the chat runs under it: floating over the chat's column (a foot) or as a popover.
  // Pushed beside the chat, or in the empty gutter, its sections sit on the pane with no card behind
  // them, as the native panel draws it (#32661; Leo, 2026-11-02: "we still HAVE AN ASININE BACKGROUND").
  const glass = placement === "overlay" && (foot !== undefined || onDismiss !== undefined);
  // Inline (a band atop the transcript, in flow): column width, no drag handle (CSS), no glass, no transcript cut-out.
  const inline = placement === "inline";
  // Floating over the chat (narrow pane's Summary popover), the chat beneath blurs itself in a see-through
  // Chromium page (ui/glass/seeThroughBlur.ts), as WebKit's backdrop does, so text never reads through (Leo
  // 2026-10-30: "I don't like the non-glassness"). Pushed or in the gutter it covers nothing.
  useSeeThroughBlur(frame, glass, chatUnderGlass, chatGlass);
  // The transcript omits the panel's box while shown (chatCut.ts), so nothing scrolls under it and its pixels
  // hold still (Leo, 2026-11-03: "the session info thing not flicker EVER when im scrolling"). Re-measures on move.
  useChatCut(
    frame,
    !inline && !presence?.leaving,
    `${placement}:${width}:${foot ?? ""}:${side}:${overlap}:${under ?? ""}`,
  );
  // The foot animates only after its first measure was drawn; opening draws it at once.
  const footKnown = foot !== undefined && foot > 0;
  // Only a falling foot (composer stack shrank) glides. A rising one (running tray, queued prompt, taller draft)
  // moves in the same frame as the stack: gliding let the card overlap the grown stack, switching its glass
  // between the App's and the page's (data-glass-keeps-underlay, seeThroughBlur.ts), a flash on each tool call
  // (Leo, 2026-11-07: "im still seeing session info flash ... when im slowly scrolling down as you're doing the
  // thinking/tool calls").
  const [footWas, setFootWas] = useState(foot);
  const [footRises, setFootRises] = useState(false);
  if (foot !== footWas) {
    setFootWas(foot);
    setFootRises(foot !== undefined && footWas !== undefined && foot > footWas);
  }
  const [footSettledState, setFootSettled] = useState(false);
  if (!footKnown && footSettledState) setFootSettled(false);
  const footSettled = footKnown && footSettledState;
  useEffect(() => {
    if (!footKnown) return;
    const doc = frame.current?.ownerDocument ?? document;
    let frameId: number | undefined;
    const schedule = () => {
      if (frameId !== undefined || isPageHidden(doc)) return;
      frameId = requestAnimationFrame(() => {
        frameId = undefined;
        setFootSettled(true);
      });
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frameId !== undefined) {
          cancelAnimationFrame(frameId);
          frameId = undefined;
        }
      } else {
        schedule();
      }
    }, doc);
    schedule();
    return () => {
      stopVisibility();
      if (frameId !== undefined) cancelAnimationFrame(frameId);
    };
  }, [footKnown]);
  // A popover hides on a press elsewhere: one capture listener on the document while it is one.
  useEffect(() => {
    const doc = frame.current?.ownerDocument;
    if (!onDismiss || !doc) return;
    const away = (event: PointerEvent) => {
      const target = event.target as Element | null;
      if (!target || typeof target.closest !== "function") return;
      if (frame.current?.contains(target)) return;
      if (target.closest(SESSION_INFO_TOGGLE)) return;
      const layer = target.closest(DISMISS_KEEPERS);
      // A containing dialog is below this panel, so pressing its content can dismiss the panel.
      if (layer && !layer.contains(frame.current)) return;
      // Capture precedes a child popup's outside-press handler. Let the portalled popup consume this dismissal;
      // only triggers owned by this panel count.
      if (frame.current?.querySelector('[aria-haspopup][data-popup-open], [aria-haspopup][aria-expanded="true"]'))
        return;
      onDismiss();
    };
    doc.addEventListener("pointerdown", away, true);
    return () => doc.removeEventListener("pointerdown", away, true);
  }, [onDismiss]);
  return (
    <aside
      {...presence?.props}
      ref={(node) => {
        frame.current = node;
        presence?.props.ref(node);
      }}
      inert={presence?.leaving}
      className={glass ? "ui-glass ui-glass-floats acpmux-session-info" : "acpmux-session-info"}
      // Its glass is the App's own popover glass, drawn under the page (ui/glass/hostGlass.ts; Leo,
      // 2026-11-06: "the session info. Like, wait, why is this not glass?").
      data-host-glass={glass ? "popover" : undefined}
      data-placement={placement}
      data-chrome={title ? "title" : onClose ? chrome : "none"}
      data-over-chat={foot !== undefined ? "" : undefined}
      data-popover={onDismiss ? "" : undefined}
      data-foot-moves={footKnown && footSettled && !footRises ? "" : undefined}
      style={
        {
          width: inline ? undefined : width,
          // Pushing, enter/exit animate its right margin from minus this (sessionInfo.css).
          "--acpmux-session-info-width": `${width}px`,
          ...(under ? { "--acpmux-session-info-top": under } : {}),
          ...(foot !== undefined ? { "--acpmux-session-info-foot": `${foot}px` } : {}),
          ...(side > 0 ? { "--acpmux-session-info-side": `${side}px` } : {}),
          ...(overlap > 0 ? { "--acpmux-session-info-overlap": `${overlap}px` } : {}),
        } as CSSProperties
      }
      aria-label={t("sessionInfo.title")}
    >
      <div
        className="acpmux-session-info__resize"
        {...RESIZE_HANDLE_PROPS}
        aria-hidden="true"
        onPointerDown={(event) => {
          if (event.button !== 0 || !frame.current || isPageHidden(event.currentTarget.ownerDocument)) return;
          event.preventDefault();
          event.currentTarget.setPointerCapture?.(event.pointerId);
          drag.current = { right: frame.current.getBoundingClientRect().right };
          frame.current.dataset.resizing = "";
          stopPress.current?.();
          stopDragVisibility.current?.();
          const doc = event.currentTarget.ownerDocument;
          stopDragVisibility.current = onPageVisibilityChange((hidden) => {
            if (hidden) cancelDrag();
          }, doc);
          stopPress.current = watchPress(doc, {
            pointerId: event.pointerId,
            end: (how, last) => {
              stopPress.current = undefined;
              stopDragVisibility.current?.();
              stopDragVisibility.current = undefined;
              if (!drag.current) return;
              if (how === "up" && last) setSessionInfoWidth(drag.current.right - last.clientX);
              drag.current = undefined;
              if (frame.current) delete frame.current.dataset.resizing;
            },
          });
        }}
        onPointerMove={(event) => {
          if (!drag.current) return;
          if (isPageHidden(event.currentTarget.ownerDocument)) {
            cancelDrag();
            return;
          }
          setSessionInfoWidth(drag.current.right - event.clientX, false);
        }}
        onDoubleClick={() => setSessionInfoWidth(SESSION_INFO_WIDTH.fallback)}
      />
      {title || (onClose && (chrome === "title" || chrome === "compact-close")) ? (
        <div className="acpmux-session-info__head">
          {title ??
            (chrome === "title" ? <span className="acpmux-session-info__title">{t("sessionInfo.title")}</span> : null)}
          {onClose && (
            <button
              type="button"
              className="acpmux-session-info-icon-button acpmux-session-info__close"
              aria-label={t("sessionInfo.close")}
              {...tooltipProps(t("sessionInfo.close"), undefined)}
              onClick={onClose}
            >
              <Icon name="action.close" size={12} />
            </button>
          )}
        </div>
      ) : (
        onClose && (
          <button
            type="button"
            className="acpmux-session-info-icon-button acpmux-session-info__close acpmux-session-info__close--floating"
            aria-label={t("sessionInfo.close")}
            {...tooltipProps(t("sessionInfo.close"), undefined)}
            onClick={onClose}
          >
            <Icon name="action.close" size={12} />
          </button>
        )
      )}
      {children}
    </aside>
  );
}

/// Panel frame for SessionInfoPresence, redrawn only when its props change (samePanelProps.ts).
export const MemoSessionInfoPanel = memo(function MemoSessionInfoPanel(props: Parameters<typeof SessionInfoPanel>[0]) {
  return <SessionInfoPanel {...props} />;
}, samePanelProps);

/// Sections for one chat, redrawn only when a prop changes: SessionInfoPresence passes identical lists while
/// contents match, so streamed tokens, no-op tool calls and usage ticks draw nothing.
export const MemoSessionInfoSections = memo(function MemoSessionInfoSections(props: Parameters<typeof SessionInfo>[0]) {
  useCountedRender("session-info:sections");
  return <SessionInfo {...props} />;
});

const NO_AGENT_SIDE: readonly AgentSideRow[] = [];

const EMPTY_WAITING: ReadonlySet<string> = new Set();
const EMPTY_ROWS: readonly AcpmuxRow[] = [];

/// The sections for one chat.
export function SessionInfo({
  summary: drawnSummary,
  machineName,
  peerKinds,
  place,
  repository,
  cloudRepositoryAvailable,
  made,
  artifacts = 0,
  documents = [],
  rows = EMPTY_ROWS,
  outputFiles,
  produced: givenProduced,
  toolCalls,
  agents = [],
  waiting = EMPTY_WAITING,
  onOpenSubagent,
  resumeSubagent,
  statuses = {},
  processes = [],
  listed = false,
  transcriptTasks = [],
  agentSide = NO_AGENT_SIDE,
  sessions = [],
  workflows = [],
  onStopWorkflow,
  workflowAgentRowVariant,
  onOpenWorkflowAgent,
  onOpenSession,
  onSetRunningLimit,
  revealed,
  onRevealed,
  onStopProcess,
  sections,
  onSection,
  onOpenSourceFile,
  onRemoveFolder,
  onOpenUrl,
  onOpenImage,
  readPromptImage,
  onOpenDocument,
  remoteControl,
  cloud,
  onSaveEnvironment,
  onReconnectMcp,
  onCompact,
  onOpenFolder,
  edits,
  onOpenChanges,
  onOpenOutputFile,
  onShowCall,
  onShowTurn,
  allSessions,
  usageSessions = allSessions,
  onOpenChat,
  onShowUsage,
  usageOwnRowLayout,
  usageCacheLayout,
  banner,
  agent,
  layout = RAIL_LAYOUT,
  projectRowLook,
  remoteControlIcon,
  more,
  onMore,
  compactLook = "more",
  imessage: imessageFixture,
}: {
  summary?: Summary;
  machineName?: string;
  peerKinds?: Readonly<Record<string, "ssh" | "cloud">>;
  /// The page's route to the chat (chatMachine.ts `chatPlace`).
  place?: ChatPlace;
  repository?: string;
  cloudRepositoryAvailable?: boolean;
  /// What the chat produced (sessionSummary).
  made?: Pick<SessionSummary, "outputs" | "pullRequests" | "scheduled"> & Partial<Pick<SessionSummary, "sources">>;
  artifacts?: number;
  /// Documents the chat produced (OutputsSection `outputArtifacts`).
  documents?: readonly OutputArtifact[];
  /// Opens a document in the side panel beside the chat.
  onOpenDocument?: (artifact: Artifact) => void;
  /// The chat's rows, for its gallery.
  rows?: readonly AcpmuxRow[];
  /// What the chat made for the person (chatOutputs.ts), if the caller reads it; else from `rows`.
  outputFiles?: ReturnType<typeof chatOutputs>;
  /// Pull requests, issues and commits the chat produced (producedLinks.ts), if the caller reads them; else from `rows`.
  produced?: readonly ProducedLink[];
  /// Tool calls in the loaded transcript (toolCallIds), if the caller reads them; else from `rows`.
  toolCalls?: ReadonlySet<string>;
  agents?: readonly Subagent[];
  waiting?: ReadonlySet<string>;
  onOpenSubagent?: (id: string) => void;
  /// Resume on a stopped subagent's line (subagents/ResumeControl.tsx).
  resumeSubagent?: ResumeActions;
  /// What the App read of the pull requests, by URL.
  statuses?: Readonly<Record<string, SessionInfoPullRequestStatus>>;
  /// The chat's background processes, in start order.
  processes?: readonly SessionInfoProcess[];
  /// The registry answered a listing: a transcript task it omits no longer runs (processes.ts `backgroundCommands`).
  listed?: boolean;
  /// Background commands the transcript knows (sessionSummary `backgroundTasks`): Claude's background Bash,
  /// Ctrl-B's included, which the registry may not list.
  transcriptTasks?: readonly SummaryBackgroundTask[];
  /// What waits on the agent, not the person (agentSide.ts): plain rows at the section's foot.
  agentSide?: readonly AgentSideRow[];
  /// The chats the agent started, listed under Subagents.
  sessions?: readonly StartedSession[];
  onOpenSession?: (sessionId: string) => void;
  /// Sets or drops the chat's running limit (SubagentLimitStepper.tsx); without it the limit only reads.
  onSetRunningLimit?: (sessionId: string, maxRunning: number | null, from?: number) => Promise<unknown>;
  /// The chat's Claude workflows (Labs): they head Background tasks, not Subagents.
  workflows?: readonly WorkflowSummary[];
  onStopWorkflow?: (id: string) => Promise<unknown>;
  /// Gallery-only alternatives for the workflow agent row.
  workflowAgentRowVariant?: WorkflowAgentRowVariant;
  /// Opens a workflow agent via its workflow transcript bridge.
  onOpenWorkflowAgent?: (agent: WorkflowAgent) => void;
  /// The section a running line's count opened, scrolled into view (`at` distinguishes asks).
  revealed?: { section: SessionInfoSectionId; at: number };
  /// The reveal has scrolled: the caller forgets it.
  onRevealed?: () => void;
  onStopProcess?: (id: string) => Promise<unknown>;
  /// Open sections; uncontrolled without `onSection`.
  sections?: SessionInfoSections;
  onSection?: (id: SessionInfoSectionId, open: boolean) => void;
  onOpenSourceFile?: (path: string) => unknown;
  /// Removes one additional directory and restarts the chat with the rest.
  onRemoveFolder?: (path: string) => Promise<unknown> | unknown;
  onOpenUrl?: (url: string) => void;
  onOpenImage?: (src: string, alt: string, path?: string) => void;
  /// A pasted image's bytes by id, for its Sources row (direct.ts `promptImage`).
  readPromptImage?: (id: string) => Promise<string | undefined>;
  remoteControl?: { on: boolean; set: (on: boolean) => void };
  cloud?: SessionInfoCloudControl;
  onSaveEnvironment?: () => Promise<unknown> | void;
  /// Reconnects a failed MCP server by name (`_acpmux/mcp/reconnect`).
  onReconnectMcp?: (server: string) => Promise<unknown>;
  /// Sends the agent `/compact`: Context's Compact session (ContextSection) and Usage's next step
  /// (UsageSection.tsx); live during a turn (queues behind it).
  onCompact?: () => void;
  /// Context's View Prompt (useSessionInfo's): no longer drawn (Lucas, 2026-11-23: "remove this button").
  onViewPrompt?: () => void;
  /// Every chat acpmux lists, this Mac's and peers', for Usage (UsageSection.tsx); unset in a subagent's panel.
  allSessions?: readonly AcpmuxSessionEntry[];
  /// Replaces `allSessions` with what sections draw (SessionInfoPresence): Usage's chats (usageEntries.ts).
  usageSessions?: readonly UsageEntry[];
  /// Opens a chat (a Usage row).
  onOpenChat?: (sessionId: string) => void;
  /// Asks acpmux for every listed chat's usage (`_acpmux/sessions` `usage: true`), once per panel show;
  /// otherwise Usage shows the last read or nothing.
  onShowUsage?: () => void;
  /// Gallery-only alternatives for Usage's own-metrics leading column.
  usageOwnRowLayout?: UsageOwnRowLayout;
  /// Gallery-only alternatives for Usage's prompt cache numbers (two rows or one).
  usageCacheLayout?: UsageCacheLayout;
  /// Opens the chat's project folder in the Files tree beside the chat.
  onOpenFolder?: (path: string) => void;
  /// Opens an Outputs file (Session Info steps aside); without it the host's path open runs.
  onOpenOutputFile?: (path: string) => void;
  /// The chat folder's git changes (changeCounts.ts) for Environment's Changes row; `onOpenChanges` opens its diff.
  edits?: { additions: number; deletions: number };
  onOpenChanges?: () => void;
  /// Shows the Bash call that started a background command in the transcript: the row's action when the
  /// terminal cannot open here (TasksSection).
  onShowCall?: (toolCallId: string) => boolean;
  onShowTurn?: (turnId: string) => void;
  /// The body's first line: whose panel it is (a subagent's, SubagentBanner).
  banner?: ReactNode;
  /// The listed subagent: its Context is the tokens and tool uses the harness reports.
  agent?: Subagent;
  /// Section layout (`RAIL_LAYOUT`); the gallery shows the others.
  layout?: RailLayout;
  /// How Environment's project row reads (EnvironmentSection's `name`); gallery shows others.
  projectRowLook?: ProjectRowLook;
  /// Remote Control's row icon (EnvironmentSection's REMOTE_CONTROL_ICON); gallery shows others.
  remoteControlIcon?: string;
  /// Show more is open (less-used sections show); without it, the pane's saved choice.
  more?: boolean;
  onMore?: (more: boolean) => void;
  /// How the default view stays short (SessionInfoGroup.tsx); gallery shows others.
  compactLook?: SessionInfoCompactLook;
  /// Gallery fixtures; false suppresses the Mac-only connector.
  imessage?: IMessageView | false;
}) {
  const t = useT();
  // Usage updates reach the sections without the pane (liveSummary.ts).
  const summary = useLiveSummary(drawnSummary);
  const liveIMessage = useIMessage(imessageFixture === undefined);
  const imessage = imessageFixture || liveIMessage;
  const language = usePaneLanguage();
  const sessionInfoState = useSessionInfoState();
  // Sections turned off in Settings are never drawn (shownSections.ts).
  const hiddenSections = useSessionInfoHiddenSections();
  const showMore = more ?? sessionInfoState.more;
  const setMore = onMore ?? setSessionInfoMore;
  const stored = sessionInfoState.sections;
  const state = sections ?? stored;
  const fold = (id: SessionInfoSectionId) => (next: boolean) => (onSection ?? setSessionInfoSection)(id, next);
  const imessageStatus = imessage?.data.status;
  useEffect(() => {
    if (!imessageStatus || imessageStatus === "connected" || !claimSessionInfoIMessageReveal()) return;
    (onSection ?? setSessionInfoSection)("connectors", true);
  }, [imessageStatus, onSection]);
  useEffect(() => {
    if (imessage?.expanded) (onSection ?? setSessionInfoSection)("connectors", true);
  }, [imessage?.expanded, onSection]);
  const [gallery, setGallery] = useState(false);
  const usage = compactingUsage(summary?.usage, summary?.usageStats, summary?.contextBreakdown);
  const known = usage !== undefined && usage.size > 0;
  // Same reading as the composer's ContextRing.
  const percent = known ? Math.round(Math.min(1, Math.max(0, usage.used / usage.size)) * 100) : 0;
  const { servers, tasks: commands } = sessionInfoLists(processes, transcriptTasks, listed);
  // A local chat opens a task's terminal; elsewhere a row shows the call that started it, if the
  // loaded transcript holds it. Wakeups and cron jobs show their creating call on any chat
  // (TasksSection `scheduledRow`). Read only then, so nothing scheduled costs no row pass.
  const local = opensProcessTerminal(summary);
  const showsCalls =
    !!onShowCall && ((!local && commands.some((command) => command.toolCallId)) || (made?.scheduled?.length ?? 0) > 0);
  const calls = showsCalls ? (toolCalls ?? toolCallIds(rows)) : undefined;
  const body = useRef<HTMLDivElement>(null);
  // Rows scrolled past the body's top or bottom fade at that edge (scrollEdges.ts, sessionInfo.css).
  // Stops following when the body unmounts.
  const edges = useScrollEdges();
  const bodyRef = useCallback(
    (node: HTMLDivElement | null) => {
      body.current = node;
      edges(node);
    },
    [edges],
  );
  // Once, so the palette or another pane reopening Session Info does not jump back here.
  // The section lights briefly (sessionInfo.css `[data-revealed]`) so revealing one already in view
  // still answers (Leo 2026-10-21: no dead clicks).
  // Not the effect's cleanup: `onRevealed` clears the reveal at once, which would put it out.
  const lit = useRef<{ section: HTMLElement; timer: number }>(undefined);
  const pendingLight = useRef<(() => void) | undefined>(undefined);
  const unlight = useCallback(() => {
    pendingLight.current?.();
    pendingLight.current = undefined;
    if (!lit.current) return;
    window.clearTimeout(lit.current.timer);
    delete lit.current.section.dataset.revealed;
    lit.current = undefined;
  }, []);
  useEffect(() => unlight, [unlight]);
  const light = useCallback(
    (id: SessionInfoSectionId) => {
      const section = body.current?.querySelector<HTMLElement>(`[data-section="${id}"]`);
      if (!section) return;
      unlight();
      const apply = () => {
        const current = body.current?.querySelector<HTMLElement>(`[data-section="${id}"]`);
        if (!current) return;
        current.scrollIntoView?.({ block: "nearest" });
        current.dataset.revealed = "";
        lit.current = { section: current, timer: window.setTimeout(unlight, REVEAL_LIT_MS) };
      };
      const doc = section.ownerDocument;
      if (!isPageHidden(doc)) {
        apply();
        return;
      }
      pendingLight.current = onPageVisibilityChange((hidden) => {
        if (hidden) return;
        pendingLight.current?.();
        pendingLight.current = undefined;
        apply();
      }, doc);
    },
    [unlight],
  );
  useLayoutEffect(() => {
    if (!revealed) return;
    // Behind Show more: open it first, and the reveal lights the section once drawn.
    if (compactLook === "more" && !showMore && tuckedSections([revealed.section], sectionOrder()).length > 0) {
      setMore(true);
      return;
    }
    light(revealed.section);
    onRevealed?.();
  }, [revealed, onRevealed, light, compactLook, showMore, setMore]);
  // Usage's Show: Subagents opens, scrolls into view and lights, like a reveal.
  const showSubagents = useCallback(() => {
    (onSection ?? setSessionInfoSection)("subagents", true);
    light("subagents");
  }, [onSection, light]);
  // On panel show, re-read Usage's numbers instead of keeping what the list last carried.
  useEffect(() => onShowUsage?.(), [onShowUsage]);
  const anyUsage = useMemo(() => !!usageSessions?.some((entry) => entry.usageStats), [usageSessions]);
  const scheduled = made?.scheduled ?? [];
  const pullRequests = visibleChanges(made?.pullRequests ?? [], statuses);
  const sources = made?.sources ?? [];
  const folders = summary?.additionalDirectories ?? NO_FOLDERS;
  // What the chat made (chatOutputs.ts): documents its replies link to and deliverables its file
  // tools created, never code edits (the Changes row has those).
  const cwd = summary?.cwd;
  const madeFiles = useMemo(() => outputFiles ?? chatOutputs(rows, cwd), [outputFiles, rows, cwd]);
  const produced = useMemo(() => givenProduced ?? producedLinks(rows, repository), [givenProduced, rows, repository]);
  // A file made then deleted drops off, as the host answers (local only: other machines' files
  // are never asked about).
  const missing = useMissingPaths(
    useMemo(() => (local ? madeFiles.map((output) => output.path) : []), [local, madeFiles]),
  );
  const outputs = useMemo(
    () => (missing.size === 0 ? madeFiles : madeFiles.filter((output) => !missing.has(output.path))),
    [madeFiles, missing],
  );
  const mcp = summary?.mcpServers ?? [];
  // "N connecting" waits the shared bound: a server that connects within it reads loaded throughout.
  const connectorsPendingShown = useConnectionQuiet(mcp.some((server) => server.status === "pending"));
  const connectorSummary = summarizeConnectors(mcp, connectorsPendingShown);
  const runningTasks = commands.filter((command) => command.state === "running").length;
  // Subagents shows only for a chat with subagents or started chats.
  const limits = summary?.subsessionLimits;
  const chatId = summary?.sessionId;
  const appPanels = useAppPanelSections(
    chatId
      ? { session_id: chatId, cwd: summary?.cwd ?? "", branch: summary?.branch, harness: summary?.harness }
      : undefined,
  );
  const [appOpen, setAppOpen] = useState<Record<string, boolean>>({});
  const appNodes: Record<string, React.ReactNode> = Object.create(null);
  for (let i = 0; i < appPanels.length; i += 1) {
    const section = appPanels[i]!;
    appNodes[section.id] = (
      <AppPanelSection
        key={section.id}
        section={section}
        open={appOpen[section.id] ?? true}
        onOpenChange={(open) => setAppOpen((current) => ({ ...current, [section.id]: open }))}
      />
    );
  }
  // Another machine's sub-sessions live on its acpmux, which takes the limit only from its own
  // person, so the line is read-only.
  const setRunningLimit =
    onSetRunningLimit && chatId && !summary?.peer
      ? (maxRunning: number | null, from?: number) => onSetRunningLimit(chatId, maxRunning, from)
      : undefined;
  const progress = !known && agent ? subagentProgress(t, language, agent) : [];
  const value = (text: string) => <span className="acpmux-session-info-section__value">{text}</span>;
  const glance = layout === "glance";
  const environment = (
    <SessionInfoSection
      id="environment"
      title={t("rail.environment")}
      open={glance || state.environment}
      onOpenChange={fold("environment")}
      bare={glance}
    >
      <EnvironmentSection
        summary={summary}
        machineName={machineName}
        peerKinds={peerKinds}
        place={place}
        repository={repository}
        cloudRepositoryAvailable={cloudRepositoryAvailable}
        remoteControl={remoteControl}
        cloud={cloud}
        // No grant rows: Revoke Granted Access in the chat menu lists them (Lucas, 2026-11-05: ChatGPT's
        // panel has none, and "Trusted this chat's private folder" read as noise).
        onSave={onSaveEnvironment}
        onOpenFolder={onOpenFolder}
        edits={edits}
        onOpenChanges={onOpenChanges}
        projectLook={projectRowLook}
        remoteControlIcon={remoteControlIcon}
      />
    </SessionInfoSection>
  );
  // Context's head is its title alone; a click unfolds share used, tokens, bar and breakdown, like
  // Claude Code desktop (Lucas, 2026-11-23: "move the tokens and percentage to the context bar";
  // 2026-11-06: "clicking on context should no longer open the context modal. instead it will just
  // expand"). The composer card's Details opens Session Info on it, unfolded and lit (App.tsx
  // `onOpenContext`).
  const context = known ? (
    <SessionInfoSection id="context" title={t("rail.context")} open={state.context} onOpenChange={fold("context")}>
      <ContextSection usage={usage} percent={percent} breakdown={summary?.contextBreakdown} />
    </SessionInfoSection>
  ) : (
    progress.length > 0 && (
      <SessionInfoSection id="context" title={t("rail.context")} open meta={value(progress.join(" · "))} />
    )
  );
  // Usage and Connectors always show in the chat's own panel, folded, so the list under Show more is
  // the same in every chat (Lucas, 2026-11-05). With nothing to list: a plain None.
  const hasConnectors = mcp.length > 0 || !!imessage;
  const connectors = (hasConnectors || !agent) && (
    <SessionInfoSection
      id="connectors"
      title={t("rail.connectors")}
      open={hasConnectors && state.connectors}
      onOpenChange={hasConnectors ? fold("connectors") : undefined}
      // Counts the attached harness inventory. A loaded MCP server does not prove provider auth, so
      // never show it as a green connected count.
      meta={value(
        !hasConnectors
          ? t("sessionInfo.none")
          : mcp.length === 0 && imessage
            ? imessage.data.status === "connected"
              ? t("rail.connected", { count: 1 })
              : t("imessage.connect")
            : connectorSummary.kind === "reconnect"
              ? t("sessionInfo.connectors.reconnect", { count: connectorSummary.count })
              : connectorSummary.kind === "connecting"
                ? t("sessionInfo.connectors.connecting", { count: connectorSummary.count })
                : t("sessionInfo.connectors.loaded", { count: connectorSummary.count }),
      )}
    >
      <ConnectorsSection servers={mcp} onReconnect={onReconnectMcp} imessage={imessage} />
    </SessionInfoSection>
  );
  const changes = pullRequests.length > 0 && (
    <SessionInfoSection
      id="changes"
      title={t("header.changes")}
      open={state.changes}
      onOpenChange={fold("changes")}
      meta={pullRequests.length > 0 ? value(String(pullRequests.length)) : undefined}
    >
      {pullRequests.length > 0 && (
        <ChangesSection pullRequests={pullRequests} statuses={statuses} onOpenBeside={onOpenUrl} />
      )}
    </SessionInfoSection>
  );
  const sourcesSection = sources.length + folders.length > 0 && (
    <SessionInfoSection
      id="sources"
      title={t("summary.sources")}
      open={state.sources}
      onOpenChange={fold("sources")}
      meta={value(String(sources.length + folders.length))}
    >
      <SourcesSection
        sources={sources}
        folders={folders}
        cwd={summary?.cwd}
        onOpenFile={onOpenSourceFile}
        onRemoveFolder={onRemoveFolder}
        onOpenBeside={onOpenUrl}
        onOpenImage={onOpenImage}
        readImage={readPromptImage}
        expanded={sessionInfoState.sourcesAll}
        onExpandedChange={setSessionInfoSourcesAll}
      />
    </SessionInfoSection>
  );
  // Rows Outputs lists (OutputsSection): documents, the gallery's one row, and files.
  const outputCount =
    produced.length +
    outputs.length +
    (onOpenDocument ? documents.length : 0) +
    (artifacts > 0 && rows.length > 0 ? 1 : 0);
  const outputsShown = produced.length + outputs.length + artifacts + (onOpenDocument ? documents.length : 0) > 0;
  const outputsSection = outputsShown && (
    <SessionInfoSection
      id="outputs"
      title={t("rail.outputs")}
      open={state.outputs}
      onOpenChange={fold("outputs")}
      meta={outputCount > 0 ? value(String(outputCount)) : undefined}
    >
      <OutputsSection
        produced={produced}
        repository={repository}
        onOpenProduced={openOnGitHub}
        files={outputs}
        artifacts={artifacts}
        documents={documents}
        onOpenDocument={onOpenDocument}
        // Opens like the reply's path chip (chips/LinkChips.tsx): via the host, which checks the path.
        // Another machine's files are read-only.
        onOpenFile={local ? (onOpenOutputFile ?? ((path) => void openOutputFile(path))) : undefined}
        onOpenArtifacts={rows.length > 0 ? () => setGallery(true) : undefined}
      />
    </SessionInfoSection>
  );
  // A workflow Background tasks lists (Labs) is not a Subagents row too.
  let listedAgents = agents;
  if (workflows.length > 0) {
    const workflowIds = new Set<string>();
    for (let i = 0; i < workflows.length; i += 1) workflowIds.add(workflows[i]!.id);
    listedAgents = agents.filter((agent) => !workflowIds.has(agent.id));
  }
  // The running limit line ("Started chats: 2 of 16 at once") shows only while started chats run or
  // wait for a slot: it counts chats, not subagents, so beside subagents alone it read as theirs
  // (Lucas, 2026-11-05, Session Info lab: "we should hide it by default then").
  const limitInUse = sessions.some((child) => child.waitsForSlot || sessionStatus(child) === "running");
  const subagentsSection = listedAgents.length + sessions.length > 0 && (
    <SessionInfoSection
      id="subagents"
      title={t("summary.subagents")}
      open={state.subagents}
      onOpenChange={fold("subagents")}
      meta={<SubagentCountsMeta agents={listedAgents} waiting={waiting} sessions={sessions} />}
    >
      {limitInUse && (
        <SubagentLimitStepper chatId={chatId} limits={limits} sessions={sessions} onSet={setRunningLimit} />
      )}
      {listedAgents.length + sessions.length > 0 && (
        <SubagentsSection
          agents={listedAgents}
          waiting={waiting}
          onOpen={onOpenSubagent}
          resume={resumeSubagent}
          sessions={sessions}
          onOpenSession={onOpenSession}
          harness={summary?.harness}
        />
      )}
    </SessionInfoSection>
  );
  // Dev servers are background commands too: their rows head the one Background tasks section.
  // Every server runs.
  const running = runningTasks + servers.length + workflows.filter((workflow) => workflow.state === "running").length;
  // A command a workflow's agent started is listed under that agent, not as the chat's own.
  const { own: ownCommands, workflows: workflowCommands } = attributeCommands(commands, workflows);
  const tasks = servers.length + commands.length + scheduled.length + workflows.length + agentSide.length > 0 && (
    <SessionInfoSection
      id="tasks"
      title={t("summary.backgroundTasks")}
      open={state.tasks}
      onOpenChange={fold("tasks")}
      // Just the count of what runs (Leo, 2026-11-23: ""running" doesn't need text").
      meta={running > 0 ? value(String(running)) : undefined}
    >
      {workflows.length > 0 && (
        <WorkflowTasks
          workflows={workflows}
          commands={workflowCommands}
          onStopCommand={onStopProcess}
          onStop={onStopWorkflow}
          onOpenWorkflowAgent={onOpenWorkflowAgent}
          agentRowVariant={workflowAgentRowVariant}
        />
      )}
      {servers.length > 0 && <ServersSection servers={servers} onStop={onStopProcess} onOpenUrl={onOpenUrl} />}
      {ownCommands.length + scheduled.length > 0 && (
        <TasksSection
          commands={ownCommands}
          scheduled={scheduled}
          onStop={onStopProcess}
          local={local}
          calls={calls}
          onShowCall={onShowCall}
        />
      )}
      {agentSide.length > 0 && <AgentSideRows rows={agentSide} />}
    </SessionInfoSection>
  );
  // Usage shows once acpmux reports spend for this chat or any listed chat.
  const ownUsage = summary?.usageStats;
  const timeBreakdown = summary?.timeBreakdown;
  const usageValue = usageMeta(t, ownUsage, language);
  const planLimits = typeof summary?.usageLimits === "object" ? summary.usageLimits : undefined;
  // acpmux reads spend from harness records, so a new chat has none for a few minutes.
  const hasUsage = Boolean(ownUsage || anyUsage || planLimits || timeBreakdown);
  const usageSection = (hasUsage || !agent) && (
    <SessionInfoSection
      id="usage"
      title={t("sessionInfo.usage")}
      open={hasUsage && state.usage}
      onOpenChange={hasUsage ? fold("usage") : undefined}
      // No own number while another chat reports some: show no value, not a made-up one.
      meta={hasUsage ? usageValue && value(usageValue) : value(t("sessionInfo.none"))}
    >
      <UsageSection
        own={ownUsage}
        planLimits={planLimits}
        sessions={usageSessions ?? []}
        chatId={chatId}
        onOpen={onOpenChat}
        onCompact={onCompact}
        onShowSubagents={subagentsSection && !hiddenSections.includes("subagents") ? showSubagents : undefined}
        locale={language}
        ownRowLayout={usageOwnRowLayout}
        cacheLayout={usageCacheLayout}
        timeBreakdown={timeBreakdown}
        onShowTurn={onShowTurn}
      />
    </SessionInfoSection>
  );
  return (
    <div ref={bodyRef} className="acpmux-session-info__body" data-layout={layout}>
      {banner}
      {/* Where it runs, what it made, what it runs: one order the person drags (SessionInfoGroup.tsx). */}
      <SessionInfoSectionList
        look={compactLook}
        more={compactLook !== "more" || showMore}
        onMoreChange={compactLook === "more" ? setMore : undefined}
        sections={withoutHiddenSections(
          {
            environment,
            context,
            usage: usageSection,
            connectors,
            changes,
            sources: sourcesSection,
            outputs: outputsSection,
            subagents: subagentsSection,
            tasks,
            ...appNodes,
          },
          hiddenSections,
        )}
      />
      {gallery && (
        <GalleryDialog
          rows={rows}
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
    </div>
  );
}
