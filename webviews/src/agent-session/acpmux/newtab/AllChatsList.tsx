// All chats on the New Tab page (Lawrence 2026-10-10, cx-n0i9): every coding agent chat on this computer, newest first, searchable. Virtualized and paged: the host asks the daemon for one page at a time (`chats.page` -> `_acpmux/chats {query, limit, cursor}`), and the next loads when its loader row scrolls into view.
// A click opens the chat in a new workspace with the agent pane; Open in terminal is in the right-click menu. Row look follows the TEMPORARY design picker (`sidebar.allChats.design`).
// With `onBring` (History page, cx-zlnl) rows select: Cmd/Ctrl-click toggles, Shift-click a range, Enter opens, the menu brings them into active sessions.
// Projects (cx-ncc.66) groups chats under project folders. Filter (cx-htpk0) narrows to live chats working or waiting on the user, or to finished ones: live at rest, then every indexed chat.
// When (ask-b75ea23533, Leo 2026-11-18: "recency is usually what's desired") writes `since:` into the search, which also takes acpmux's other operators (`harness:`, `in:`, `title:`, `before:`, `-word`, `"a phrase"`; chatQueryTerms.ts).
import React, { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";

import { ContextMenu, type ContextMenuOpening } from "../../../ui/ContextMenu";

import { VirtualList } from "../../../ui/VirtualList";
import { useT } from "../i18n";

import { AgentMark } from "../tabMarks";
import type { HarnessIconSpec } from "../../shared/harnessIcons";
import { ageLabel, nextAgeLabel } from "../newTabModel";
import { useNt } from "./strings";
import { useLabelClock } from "../clock";
import { ChatFilterMenu, type ChatStatusFilter } from "./ChatFilterMenu";
import { ChatRecencyMenu } from "./ChatRecencyMenu";
import { liveMatches, withRecency } from "./chatQueryTerms";
import { AllChatsLoading } from "./AllChatsLoading";
import { useLasting } from "../../../ui/lasting";
import { useAutoRetry } from "../autoRetry";
import {
  type AllChatsRow,
  type LoadChatsPage,
  CHATS_READ_CEILING_MS,
  type ChatProject,
  projectGroups,
  useChatPages,
  useChatOpenFeedback,
  watchable,
} from "./allChatsListModel";
import { pressToOpen } from "../../../ui/pressToOpen";
import { useChatListStatusPills } from "../chatDisplay";
import { WithFacts } from "../chips/FactsHoverCard";
/// A running chat or one waiting on the user (acpmux's own sessions): it leads the list, showing its state in place of the age.
export type ActiveChat = {
  id: string;
  title: string;
  harness?: string;
  /// The icon the chat set (acpmux `icon`), drawn over its harness mark.
  icon?: HarnessIconSpec;
  state: "input" | "running" | "failed" | "error" | "unread" | "idle";
  label: string;
};

/// Header Filter: All is the full list. Only live chats carry a state, so Working and Needs input show live chats alone; Done adds the indexed chats after them. A failed or broken turn waits on the user like a question.
const FILTER_STATES: Record<Exclude<ChatStatusFilter, "all">, ReadonlySet<ActiveChat["state"]>> = {
  working: new Set(["running"]),
  input: new Set(["input", "failed", "error"]),
  done: new Set(["unread", "idle"]),
};

const ROW_HEIGHT = 30;
const estimateRowHeight = () => ROW_HEIGHT;
/// Above this many rows in a `scrollParent` list, live and lead sections virtualize like the
/// indexed list below them so hundreds of active workspaces mount only the rows near the viewport.
const VIRTUALIZE_LIVE_MIN = 24;
const NO_ACTIVE: ActiveChat[] = [];

/// One list row in Projects view: a project header or a chat.
type ListEntry = { kind: "project"; project: ChatProject; open: boolean } | { kind: "chat"; row: AllChatsRow };

function projectListEntries(rows: AllChatsRow[], folded: ReadonlySet<string>): ListEntry[] {
  const entries: ListEntry[] = [];
  for (const project of projectGroups(rows)) {
    const open = !folded.has(project.key);
    entries.push({ kind: "project", project, open });
    if (open) {
      for (const row of project.rows) entries.push({ kind: "chat", row });
    }
  }
  return entries;
}

function projectNameOf(cwd: string | undefined): string | undefined {
  if (!cwd) return undefined;
  let end = cwd.length;
  while (end > 0 && cwd.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return undefined;
  const slash = cwd.lastIndexOf("/", end - 1);
  return slash < 0 ? cwd.slice(0, end) : cwd.slice(slash + 1, end);
}

const NO_KEYS: string[] = [];

/// Cmd/Ctrl-click toggles, Shift-click selects the range from the last clicked row, in list order. A new query clears it. `click`, `collapse` and `clear` keep their identity (reading the last render's rows) so rows stay memoized; `has` is a Set rebuilt per change for O(1) lookup.
function useSelection(rows: AllChatsRow[], query: string) {
  const [selected, setSelected] = useState<string[]>(NO_KEYS);
  const anchor = useRef<string | undefined>(undefined);
  const shown = useRef(rows);
  useLayoutEffect(() => {
    shown.current = rows;
  });
  const clear = useCallback(() => setSelected((current) => (current.length === 0 ? current : NO_KEYS)), []);
  useEffect(() => {
    clear();
    anchor.current = undefined;
  }, [query, clear]);
  /// True when the click selected (a modifier was held); false leaves it to open.
  const click = useCallback(
    (event: React.MouseEvent, key: string): boolean => {
      if (event.shiftKey) {
        const rows = shown.current;
        const from = rows.findIndex((row) => row.key === anchor.current);
        const to = rows.findIndex((row) => row.key === key);
        if (from < 0 || to < 0) {
          anchor.current = key;
          setSelected([key]);
        } else {
          setSelected(rows.slice(Math.min(from, to), Math.max(from, to) + 1).map((row) => row.key));
        }
        return true;
      }
      if (event.metaKey || event.ctrlKey) {
        anchor.current = key;
        setSelected((current) => (current.includes(key) ? current.filter((k) => k !== key) : [...current, key]));
        return true;
      }
      anchor.current = key;
      clear();
      return false;
    },
    [clear],
  );
  /// A plain open: the selection collapses to `key`, which anchors the next Shift-click.
  const collapse = useCallback(
    (key: string) => {
      anchor.current = key;
      clear();
    },
    [clear],
  );
  const has = useMemo(() => new Set(selected), [selected]);
  return { selected, has, click, collapse, clear };
}

/// A chat's age ("5m") on the shared minute clock (clock.ts useLabelClock): it wakes only when its own text changes, so the row never takes the clock.
function ChatAge({ at }: { at: number }) {
  const t = useT();
  const now = useLabelClock(at, nextAgeLabel);
  const age = ageLabel(at, now, t);
  return age ? <span className="nt-all-meta">{age}</span> : null;
}

type ChatRowProps = {
  chatKey: string;
  harness: string;
  title: string | undefined;
  cwd: string | undefined;
  updatedAt: number;
  index: number;
  setSize: number;
  style: React.CSSProperties;
  showProject: boolean;
  showAge: boolean;
  /// Fixed clock (tests, gallery); unset, ChatAge reads the shared clock.
  now: number | undefined;
  selected: boolean;
  busy: boolean;
  onPress(key: string): void;
  onClickRow(event: React.MouseEvent, key: string): void;
  deferPress(key: string): boolean;
  onMenu(key: string): void;
};

/// One chat row. Props are this chat's values or identity-stable callbacks (VirtualList hands the same frozen `style` while the place holds), so other chats' changes, scroll steps and clock ticks render no other row.
const ChatRow = memo(function ChatRow({
  chatKey,
  harness,
  title: given,
  cwd,
  updatedAt,
  index,
  setSize,
  style,
  showProject,
  showAge,
  now,
  selected,
  busy,
  onPress,
  onClickRow,
  deferPress,
  onMenu,
}: ChatRowProps) {
  const t = useT();
  const title = given ?? t("sidebar.newChat");
  // The project tells untitled chats apart ("New chat · cmux").
  const project = projectNameOf(cwd);
  const age = showAge && now !== undefined ? ageLabel(updatedAt, now, t) : undefined;
  return (
    <div
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a virtualized row (absolute, transformed), not a flow <li>
      role="listitem"
      className="nt-all-item"
      style={style}
      aria-posinset={index + 1}
      aria-setsize={setSize}
      onContextMenuCapture={() => onMenu(chatKey)}
    >
      <button
        type="button"
        className="nt-all-row"
        data-focus-ring="row"
        data-untitled={given ? undefined : true}
        data-selected={selected ? true : undefined}
        aria-busy={busy}
        // A plain press opens at once; Cmd/Shift-click selects on release; a press on a multi-selected row waits for release (the Finder rule).
        {...pressToOpen(() => onPress(chatKey), {
          deferPress: () => deferPress(chatKey),
          onClick: (event) => onClickRow(event, chatKey),
        })}
      >
        <span className="nt-all-glyph">
          <AgentMark harness={harness} />
        </span>
        <span className="nt-all-title">{title}</span>
        {project && showProject && (
          <WithFacts facts={[{ value: cwd ?? "", code: true }]}>
            {(facts) => (
              <span {...facts} className="nt-all-project">
                {project}
              </span>
            )}
          </WithFacts>
        )}
        {age && <span className="nt-all-meta">{age}</span>}
        {showAge && now === undefined && updatedAt ? <ChatAge at={updatedAt} /> : null}
      </button>
    </div>
  );
});

/// A project header (Projects only); a press folds or unfolds its chats.
const ProjectRow = memo(function ProjectRow({
  projectKey,
  label,
  chats,
  open,
  index,
  setSize,
  style,
  onToggle,
}: {
  projectKey: string;
  label: string | undefined;
  chats: number;
  open: boolean;
  index: number;
  setSize: number;
  style: React.CSSProperties;
  onToggle(key: string, open: boolean): void;
}) {
  const nt = useNt();
  return (
    <div
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a virtualized row (absolute, transformed), not a flow <li>
      role="listitem"
      className="nt-all-item"
      style={style}
      aria-posinset={index + 1}
      aria-setsize={setSize}
    >
      <button
        type="button"
        className="nt-all-group"
        data-focus-ring="row"
        aria-expanded={open}
        onClick={() => onToggle(projectKey, open)}
      >
        <svg className="nt-all-group-chevron" viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">
          <path d="m6 4 4 4-4 4" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
        </svg>
        <span className="nt-all-group-name">{label ?? nt("noProject")}</span>
        <span className="nt-all-group-count">{chats}</span>
      </button>
    </div>
  );
});

/// A live chat's state as a small pill (Taste Board #19, `agentPane.display.chatListStatusPills`): Running, Needs you, Done or Failed. Idle shows none.
function ChatStatusPill({ state }: { state: ActiveChat["state"] }) {
  const t = useT();
  const nt = useNt();
  const tone = PILL_TONE[state];
  if (!tone) return null;
  const word =
    tone === "running"
      ? nt("card.running")
      : tone === "input"
        ? t("needsYou.title")
        : tone === "done"
          ? nt("filter.done")
          : t("header.failed");
  return (
    <span className="nt-all-pill" data-tone={tone}>
      {word}
    </span>
  );
}

/// Pill per state: a broken turn or lost agent reads Failed; idle has none.
const PILL_TONE: Record<ActiveChat["state"], "running" | "input" | "done" | "failed" | undefined> = {
  running: "running",
  input: "input",
  unread: "done",
  failed: "failed",
  error: "failed",
  idle: undefined,
};

/// A live chat's row, leaders too: right-click menu is Open, like its click (cx-2lm4), shared at the list level so mounting many live chats creates one ContextMenu instead of N. Takes the chat's values, not the chat, since the page rebuilds chat objects each render.
const LiveChatRow = memo(function LiveChatRow({
  id,
  title,
  harness,
  icon,
  state,
  label,
  pill,
  labelIsState,
  style,
  index,
  setSize,
  onOpen,
  onMenu,
}: {
  id: string;
  title: string;
  harness: string | undefined;
  icon?: HarnessIconSpec | undefined;
  state: ActiveChat["state"];
  label: string;
  /// Status Pills in All Chats is on: the row ends with its state's pill (ChatStatusPill).
  pill: boolean;
  /// The label says the state (live chat), so the pill replaces it. A leader's label ("13 reporting") stays, pill after.
  labelIsState: boolean;
  style?: React.CSSProperties;
  index?: number;
  setSize?: number;
  onOpen(id: string): void;
  onMenu(id: string): void;
}) {
  const pillShown = pill && PILL_TONE[state] !== undefined;
  const button = (
    <button
      type="button"
      className="nt-all-row"
      data-focus-ring="row"
      data-state={state}
      data-live-id={id}
      {...pressToOpen(() => onOpen(id))}
    >
      <span className="nt-all-glyph">
        <AgentMark harness={harness} icon={icon} />
      </span>
      <span className="nt-all-title">{title}</span>
      {pillShown && labelIsState ? null : <span className="nt-all-state">{label}</span>}
      {pillShown && <ChatStatusPill state={state} />}
    </button>
  );
  if (style) {
    return (
      <div
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a virtualized row (absolute, transformed), not a flow <li>
        role="listitem"
        className="nt-all-item"
        style={style}
        aria-posinset={index !== undefined ? index + 1 : undefined}
        aria-setsize={setSize}
        onContextMenuCapture={() => onMenu(id)}
      >
        {button}
      </div>
    );
  }
  return <li onContextMenuCapture={() => onMenu(id)}>{button}</li>;
});

export function AllChatsList({
  load,
  onOpen,
  active = [],
  leads = [],
  onOpenActive,
  onOpenInTerminal,
  onViewOnly,
  onBring,
  now: fixedNow,
  scrollParent,
}: {
  load: LoadChatsPage;
  onOpen(key: string): unknown;
  active?: ActiveChat[];
  /// Leaders (leads.ts): live chats others report to, listed once above the live chats; a click opens like a live chat's.
  leads?: ActiveChat[];
  onOpenActive?(id: string): void;
  onOpenInTerminal?(key: string): void;
  /// View Only: shows a Claude Code or Codex chat in a tab, following the app that runs it without running it, until Take Over (`chats.watch`, same opener as `cmux agent view`).
  onViewOnly?(key: string): void;
  /// Rows select; the menu's Bring into Active Sessions opens the selection (cx-zlnl).
  onBring?(keys: string[]): unknown;
  now?: number;
  /** New Tab scrolls the whole page; History keeps its own list viewport. */
  scrollParent?: string;
}) {
  const t = useT();
  const nt = useNt();
  // Ages come from the shared clock (clock.ts) in each ChatAge, like the New Tab cards. `fixedNow` (tests, gallery) freezes them.
  const { state, fetchPage, search } = useChatPages(load);
  const openFeedback = useChatOpenFeedback(onOpen, onBring);
  const menuKey = useRef<string | undefined>(undefined);
  const [menuTarget, setMenuTarget] = useState<string | undefined>(undefined);
  const { rows, nextCursor } = state;
  // The skeleton holds row layout during a read. A failed first page, or a read unanswered past the ceiling, is retried automatically (autoRetry.ts): retrying is the only answer, so no one decides (Leo, 2026-11-22). The skeleton stays; only a lasting failure shows one quiet line, no button.
  const waiting = rows.length === 0 && (!state.loaded || state.loading || (!state.ready && !state.failed));
  const unanswered = useLasting(rows.length === 0 && (!state.loaded || state.loading), CHATS_READ_CEILING_MS);
  // A read past the ceiling is stuck: the next ask starts a new one over it.
  const { stillTrying: firstStillTrying } = useAutoRetry(
    state.failed || unanswered,
    () => fetchPage(state.query, undefined),
    { busy: state.loading && !unanswered },
  );
  // A failed later page keeps its cursor and loader row, retried the same way.
  const failedCursor = nextCursor !== undefined && state.failedCursor === nextCursor ? nextCursor : undefined;
  const { stillTrying: pageStillTrying } = useAutoRetry(
    failedCursor,
    () => {
      if (failedCursor) fetchPage(state.query, failedCursor);
    },
    { busy: state.loading },
  );
  const [view, setView] = useState<"chats" | "projects">("chats");
  const [filter, setFilter] = useState<ChatStatusFilter>("all");
  // Working and Needs input are live-only; indexed rows are finished chats.
  const indexed = filter === "all" || filter === "done";
  // A search hides live chats under All, as before; a live-only filter searches their titles. `since:` alone hides none: a live chat is in use now.
  const searched = withRecency(state.query.trim(), "any") !== "";
  const activeShown = useMemo(
    () =>
      filter === "all"
        ? searched
          ? NO_ACTIVE
          : active
        : active.filter(
            (chat) => FILTER_STATES[filter].has(chat.state) && (indexed ? !searched : liveMatches(chat, state.query)),
          ),
    [active, filter, indexed, searched, state.query],
  );
  // Leaders show under All with no search; a filter or search is about chats.
  const leadsShown = useMemo(() => (filter === "all" && !searched ? leads : NO_ACTIVE), [filter, leads, searched]);
  // Row callbacks keep their identity and read this render's values.
  const latest = useRef({ openFeedback, onOpenActive, onBring, selection: NO_KEYS as string[] });
  const openActive = useCallback((id: string) => latest.current.onOpenActive?.(id), []);
  const liveMenuId = useRef<string | undefined>(undefined);
  const [liveMenuTarget, setLiveMenuTarget] = useState<string | undefined>(undefined);
  const liveMenu = useCallback((id: string) => {
    liveMenuId.current = id;
  }, []);
  const clearLiveMenu = useCallback(() => {
    liveMenuId.current = undefined;
  }, []);
  const openLiveMenu = useCallback((opening?: ContextMenuOpening) => {
    const target = opening?.target;
    const fromTarget =
      target && typeof (target as Element).closest === "function"
        ? (target as Element).closest<HTMLElement>("[data-live-id]")?.dataset.liveId
        : undefined;
    setLiveMenuTarget(fromTarget ?? liveMenuId.current);
  }, []);
  const liveMenuItems = useMemo(
    () => [
      {
        id: "open",
        label: nt("row.open"),
        disabled: !liveMenuTarget,
        onSelect: () => {
          if (liveMenuTarget) latest.current.onOpenActive?.(liveMenuTarget);
        },
      },
    ],
    [nt, liveMenuTarget],
  );
  const pills = useChatListStatusPills();
  const liveRow = (chat: ActiveChat, lead: boolean) => (
    <LiveChatRow
      key={chat.id}
      id={chat.id}
      title={chat.title}
      harness={chat.harness}
      icon={chat.icon}
      state={chat.state}
      label={chat.label}
      pill={pills}
      labelIsState={!lead}
      onOpen={openActive}
      onMenu={liveMenu}
    />
  );
  const renderActiveRow = useCallback(
    (index: number, style: React.CSSProperties) => {
      const chat = activeShown[index];
      if (!chat) return null;
      return (
        <LiveChatRow
          key={chat.id}
          id={chat.id}
          title={chat.title}
          harness={chat.harness}
          icon={chat.icon}
          state={chat.state}
          label={chat.label}
          pill={pills}
          labelIsState
          style={style}
          index={index}
          setSize={activeShown.length}
          onOpen={openActive}
          onMenu={liveMenu}
        />
      );
    },
    [activeShown, pills, openActive, liveMenu],
  );
  const renderLeadRow = useCallback(
    (index: number, style: React.CSSProperties) => {
      if (index === 0) {
        return (
          <div key="leads-head" className="nt-all-item nt-all-leads-head" style={style} aria-hidden="true">
            <span className="nt-all-group-name">{nt("leads")}</span>
            <span className="nt-all-group-count">{leadsShown.length}</span>
          </div>
        );
      }
      const chat = leadsShown[index - 1];
      if (!chat) return null;
      return (
        <LiveChatRow
          key={chat.id}
          id={chat.id}
          title={chat.title}
          harness={chat.harness}
          icon={chat.icon}
          state={chat.state}
          label={chat.label}
          pill={pills}
          labelIsState={false}
          style={style}
          index={index - 1}
          setSize={leadsShown.length}
          onOpen={openActive}
          onMenu={liveMenu}
        />
      );
    },
    [leadsShown, nt, pills, openActive, liveMenu],
  );
  const [folded, setFolded] = useState<ReadonlySet<string>>(() => new Set());
  const projectEntries = useMemo(
    () => (view === "projects" ? projectListEntries(rows, folded) : null),
    [rows, view, folded],
  );
  // A Shift-click range runs over chats as shown; in Chats view that is `rows` directly with no allocation.
  const shown = useMemo(
    () =>
      projectEntries === null ? rows : projectEntries.flatMap((entry) => (entry.kind === "chat" ? [entry.row] : [])),
    [projectEntries, rows],
  );
  const selection = useSelection(shown, state.query);
  // The menu acts on the selection if the clicked row is in it, else on that row.
  const menuKeys = menuTarget ? (selection.has.has(menuTarget) ? selection.selected : [menuTarget]) : [];
  // With a selection, Enter opens and Escape clears. The page listens, not rows: WebKit doesn't focus a button on click, so no row has focus after Cmd/Shift-click.
  const { selected, clear, collapse, click } = selection;
  useLayoutEffect(() => {
    latest.current = { openFeedback, onOpenActive, onBring, selection: selected };
  });
  const pressChat = useCallback(
    (key: string) => {
      collapse(key);
      latest.current.openFeedback.open(key);
    },
    [collapse],
  );
  const clickChat = useCallback(
    (event: React.MouseEvent, key: string) => {
      if (latest.current.onBring && click(event, key)) return;
      latest.current.openFeedback.open(key);
    },
    [click],
  );
  const deferChatPress = useCallback((key: string) => {
    const { onBring: bringing, selection: keys } = latest.current;
    return !!bringing && keys.length > 1 && keys.includes(key);
  }, []);
  const chatMenu = useCallback((key: string) => {
    menuKey.current = key;
  }, []);
  const toggleProject = useCallback(
    (key: string, open: boolean) => {
      // A folded chat can't stay selected: Enter or Bring would act on hidden rows.
      clear();
      setFolded((current) => {
        const next = new Set(current);
        if (open) next.add(key);
        else next.delete(key);
        return next;
      });
    },
    [clear],
  );
  useEffect(() => {
    if (!onBring || selected.length === 0) return;
    const onKey = (event: KeyboardEvent) => {
      const target = event.target as HTMLElement | null;
      // Focused controls keep their native keys: swallowing Enter on a button (open failure's Try again, a header tab) would open the selection instead.
      const control = target?.closest("button, input, textarea, select, a, [role=menu]");
      if (event.defaultPrevented || (control && !control.classList.contains("nt-all-row"))) return;
      if (event.key === "Enter") {
        event.preventDefault();
        openFeedback.bring(selected);
        clear();
      } else if (event.key === "Escape") {
        event.preventDefault();
        clear();
      }
    };
    // ui-allow: page-wide Enter/Escape for a selection; WebKit leaves no row focused after a click
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [onBring, selected, clear, openFeedback]);
  // With every project folded nothing scrolls the loader away: it would fetch page after page.
  const entryCount = projectEntries === null ? rows.length : projectEntries.length;
  const pages = projectEntries === null || shown.length > 0;
  const count = entryCount + (nextCursor && pages ? 1 : 0);
  // aria-setsize: -1 (unknown, per ARIA) while another page may come, then the total. A count growing per page re-rendered every mounted row and was never the total.
  const setSize = nextCursor && pages ? -1 : entryCount;
  const loadMore = useCallback(
    (element: HTMLElement | null) => {
      if (element && nextCursor) fetchPage(state.query, nextCursor);
    },
    [fetchPage, nextCursor, state.query],
  );
  const renderRow = useCallback(
    (index: number, style: React.CSSProperties) => {
      let row: AllChatsRow | undefined;
      if (projectEntries === null) {
        row = rows[index];
      } else {
        const entry = projectEntries[index];
        if (entry?.kind === "project") {
          const { project, open } = entry;
          return (
            <ProjectRow
              key={`project-${project.key}`}
              projectKey={project.key}
              label={project.label}
              chats={project.rows.length}
              open={open}
              index={index}
              setSize={setSize}
              style={style}
              onToggle={toggleProject}
            />
          );
        }
        row = entry?.row;
      }
      if (!row) {
        // The loader row stays while a failed page is retried (its ref fires once per mount, so it asks nothing more); a lasting failure becomes one quiet line, held through later asks (`stillTrying` spans attempts) until a page lands.
        if (pageStillTrying) {
          return (
            <output key={`more-${nextCursor}`} className="nt-all-item nt-chats-failed" style={style}>
              {nt("chatsStillLoading")}
            </output>
          );
        }
        return <div key={`more-${nextCursor}`} ref={loadMore} className="nt-all-item is-loader" style={style} />;
      }
      return (
        <ChatRow
          key={row.key}
          chatKey={row.key}
          harness={row.harness}
          title={row.title}
          cwd={row.cwd}
          updatedAt={row.updatedAt}
          index={index}
          setSize={setSize}
          style={style}
          showProject={state.design !== "quiet" && view === "chats"}
          showAge={state.design !== "quiet"}
          now={fixedNow}
          selected={selection.has.has(row.key)}
          busy={openFeedback.opening === row.key}
          onPress={pressChat}
          onClickRow={clickChat}
          deferPress={deferChatPress}
          onMenu={chatMenu}
        />
      );
    },
    [
      projectEntries,
      rows,
      setSize,
      toggleProject,
      pageStillTrying,
      nextCursor,
      nt,
      loadMore,
      state.design,
      view,
      fixedNow,
      selection.has,
      openFeedback.opening,
      pressChat,
      clickChat,
      deferChatPress,
      chatMenu,
    ],
  );
  const items = [
    ...(onBring
      ? [
          {
            id: "bring",
            label: nt("bringIntoActive"),
            disabled: menuKeys.length === 0,
            onSelect: () => {
              openFeedback.bring(menuKeys);
              selection.clear();
            },
          },
        ]
      : []),
    ...(onOpenInTerminal
      ? [
          {
            id: "terminal",
            label: t("shell.openInTerminal"),
            disabled: !menuTarget,
            onSelect: () => menuTarget && onOpenInTerminal(menuTarget),
          },
        ]
      : []),
    ...(onViewOnly
      ? [
          {
            id: "viewOnly",
            label: nt("viewOnly"),
            disabled: !menuTarget || !watchable(menuTarget),
            onSelect: () => menuTarget && watchable(menuTarget) && onViewOnly(menuTarget),
          },
        ]
      : []),
  ];
  return (
    <section className="nt-all" aria-label={nt("chats")} onContextMenuCapture={clearLiveMenu}>
      <header className="nt-chats-head">
        {(["chats", "projects"] as const).map((choice) => (
          <button
            key={choice}
            type="button"
            className={`nt-chats-tab${view === choice ? " is-selected" : ""}`}
            aria-pressed={view === choice}
            onClick={() => {
              selection.clear();
              setView(choice);
            }}
          >
            {nt(choice)}
          </button>
        ))}
        <ChatFilterMenu
          filter={filter}
          onFilter={(next) => {
            selection.clear();
            setFilter(next);
          }}
        />
        <ChatRecencyMenu
          query={state.query}
          onRecency={(recency) => {
            selection.clear();
            search(withRecency(state.query, recency));
          }}
        />
        <label className="nt-all-search" title={nt("searchHelp", { date: searchExampleDate() })}>
          <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true">
            <circle cx="7" cy="7" r="4.5" fill="none" stroke="currentColor" strokeWidth="1.4" />
            <path d="m10.5 10.5 3 3" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
          </svg>
          <input
            type="search"
            value={state.query}
            placeholder={t("sidebar.searchPlaceholder")}
            aria-label={t("sidebar.search")}
            onChange={(event) => search(event.currentTarget.value)}
          />
        </label>
      </header>
      {openFeedback.failure && (
        <div className="nt-chats-empty nt-chats-failed" role="alert">
          {openFeedback.failure.message}
          {/* retry-prompt-ok: opening a chat opens a workspace and moves the person to it; asked again
              on its own it would pull them away later, so only their click opens it again. */}
          {openFeedback.failure.key && (
            <button
              type="button"
              className="nt-chats-retry"
              onClick={() => {
                const key = openFeedback.failure?.key;
                if (key) openFeedback.open(key);
              }}
            >
              {t("picker.tryAgain")}
            </button>
          )}
        </div>
      )}
      {(leadsShown.length > 0 || activeShown.length > 0) && (
        <ContextMenu className="nt-row-host" ignore=".nt-all-leads-head" items={liveMenuItems} onOpen={openLiveMenu}>
          {leadsShown.length > 0 &&
            (scrollParent && leadsShown.length > VIRTUALIZE_LIVE_MIN ? (
              <VirtualList
                className="nt-all-active nt-all-leads"
                scrollParent={scrollParent}
                // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- VirtualList's role prop, its scroller is a div
                role="list"
                label={nt("leads")}
                count={leadsShown.length + 1}
                estimateSize={estimateRowHeight}
                overscan={10}
                renderRow={renderLeadRow}
              />
            ) : (
              <ul className="nt-all-active nt-all-leads" aria-label={nt("leads")}>
                <li className="nt-all-leads-head" aria-hidden="true">
                  <span className="nt-all-group-name">{nt("leads")}</span>
                  <span className="nt-all-group-count">{leadsShown.length}</span>
                </li>
                {leadsShown.map((chat) => liveRow(chat, true))}
              </ul>
            ))}
          {activeShown.length > 0 &&
            (scrollParent && activeShown.length > VIRTUALIZE_LIVE_MIN ? (
              <VirtualList
                className="nt-all-active"
                scrollParent={scrollParent}
                // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- VirtualList's role prop, its scroller is a div
                role="list"
                label={t("sidebar.active")}
                count={activeShown.length}
                estimateSize={estimateRowHeight}
                overscan={10}
                renderRow={renderActiveRow}
              />
            ) : (
              <ul className="nt-all-active" aria-label={t("sidebar.active")}>
                {activeShown.map((chat) => liveRow(chat, false))}
              </ul>
            ))}
        </ContextMenu>
      )}
      {!indexed ? (
        activeShown.length === 0 && <p className="nt-chats-empty">{t("sidebar.noMatches")}</p>
      ) : rows.length === 0 && (waiting || state.failed || unanswered) ? (
        firstStillTrying ? (
          <output className="nt-chats-empty nt-chats-failed">{nt("chatsStillLoading")}</output>
        ) : (
          <AllChatsLoading rowHeight={ROW_HEIGHT} design={state.design} view={view} />
        )
      ) : state.loaded && rows.length === 0 ? (
        state.ready && <p className="nt-chats-empty">{state.query ? t("sidebar.noMatches") : nt("noChats")}</p>
      ) : (
        <ContextMenu className="nt-all-host" items={items} onOpen={() => setMenuTarget(menuKey.current)}>
          <div className="nt-all-scroll" onContextMenuCapture={() => (menuKey.current = undefined)}>
            <VirtualList
              className="nt-all-list"
              scrollParent={scrollParent}
              // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- VirtualList's role prop, its scroller is a div
              role="list"
              label={nt("allChats")}
              count={count}
              estimateSize={estimateRowHeight}
              overscan={10}
              renderRow={renderRow}
            />
          </div>
        </ContextMenu>
      )}
    </section>
  );
}

/** The search tooltip's `before:` example: the first of last month, so it never names a stale hard-coded date. */
export function searchExampleDate(now: number = Date.now()): string {
  const day = new Date(now);
  const first = new Date(day.getFullYear(), day.getMonth() - 1, 1);
  return `${first.getFullYear()}-${String(first.getMonth() + 1).padStart(2, "0")}-01`;
}
