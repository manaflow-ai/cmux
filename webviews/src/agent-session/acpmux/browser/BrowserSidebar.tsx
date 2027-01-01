import { memo, startTransition, useMemo, useState } from "react";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { SessionMark } from "../../shared/AgentMark";
import { WithFacts, type HoverFact } from "../chips/FactsHoverCard";
import { useT } from "../i18n";
import { activityTime, listed, sessionTitle, type AcpmuxSessionEntry } from "../sessionList";
import { signOutBrowserDevice } from "../browserDevice";
import { Button } from "../../../ui/Button";
import {
  filterPreparedWorkspaces,
  linkedSessions,
  prepareBrowserWorkspaces,
  type BrowserWorkspaces,
  type PreparedWorkspace,
  type PreparedWorkspaceChat,
} from "./workspaces";

type PreparedSession = {
  row: AcpmuxSessionEntry;
  title: string;
  titleLower: string;
  cwdLower: string;
  peerLower: string;
  facts: readonly HoverFact[];
};

type PreparedWorkspaceView = {
  entry: PreparedWorkspace<AcpmuxSessionEntry>;
  facts: readonly (HoverFact | false)[];
  chats: readonly {
    prepared: PreparedWorkspaceChat<AcpmuxSessionEntry>;
    facts: readonly (HoverFact | false)[];
  }[];
};

function compareSessions(a: AcpmuxSessionEntry, b: AcpmuxSessionEntry): number {
  return Number(!!b.pinned) - Number(!!a.pinned) || (activityTime(b) ?? 0) - (activityTime(a) ?? 0);
}

export const BrowserSidebar = memo(function BrowserSidebar({
  sessions,
  workspaces,
  selected,
  onSelect,
  onRefresh,
}: {
  sessions: AcpmuxSessionEntry[];
  workspaces?: BrowserWorkspaces;
  selected?: string;
  onSelect(id: string): void;
  onRefresh?(): void;
}) {
  const t = useT();
  // Its rows ease out at an edge with more beyond it, as the app sidebar's do (Leo, 2026-11-22).
  const edges = useScrollEdges();
  // The field's text is urgent: it is drawn in the keystroke's own frame. The filter the rows read is a
  // transition (https://react.dev/reference/react/startTransition): the rows are their own memo, so the
  // key's urgent render is the field alone; React renders the rows after it, yields to the next key, and
  // drops a render a newer key made stale.
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState("");
  return (
    <nav ref={edges} className="acpmux-browser-sidebar ui-scroll-edge-fade" aria-label={t("ledger.group.workspace")}>
      <div className="acpmux-browser-sidebar-heading">
        <h2>{t("ledger.group.workspace")}</h2>
        {onRefresh && (
          <button type="button" onClick={onRefresh}>
            {t("permission.refresh")}
          </button>
        )}
        <Button variant="ghost" size="sm" onClick={signOutBrowserDevice}>
          {t("browserSignIn.signOut")}
        </Button>
      </div>
      <input
        type="search"
        value={query}
        aria-label={t("sidebar.search")}
        placeholder={t("sidebar.searchPlaceholder")}
        onChange={(event) => {
          const next = event.currentTarget.value;
          setQuery(next);
          startTransition(() => setFilter(next));
        }}
      />
      <SidebarRows
        sessions={sessions}
        workspaces={workspaces}
        selected={selected}
        onSelect={onSelect}
        filter={filter}
      />
    </nav>
  );
});

const WorkspaceSection = memo(function WorkspaceSection({
  view,
  selectedSessionId,
  onSelect,
  noSessionsLabel,
}: {
  view: PreparedWorkspaceView;
  selectedSessionId?: string;
  onSelect(id: string): void;
  noSessionsLabel: string;
}) {
  const { workspace, heading } = view.entry;
  return (
    <details data-workspace={workspace.id} open>
      {/* Its text is cut with an ellipsis: the whole title, and the name when it differs, show on the
          hover card (a tooltip names only a control that shows no text). */}
      <WithFacts facts={view.facts}>{(facts) => <summary {...facts}>{heading}</summary>}</WithFacts>
      <div className="acpmux-browser-workspace-chats">
        {!view.chats.length && <p>{noSessionsLabel}</p>}
        {view.chats.map(({ prepared, facts: chatFacts }) => {
          const { chat, session, title } = prepared;
          // Another machine's chat cannot open here, but it stays hoverable and focusable for its
          // card (aria-disabled, not disabled, which takes neither); the click does nothing.
          return (
            <WithFacts key={chat.tabId} facts={chatFacts}>
              {(facts) => (
                <button
                  {...facts}
                  type="button"
                  data-chat={chat.sessionId}
                  data-tab={chat.tabId}
                  aria-disabled={!chat.local || !chat.sessionId || undefined}
                  aria-current={chat.local && chat.sessionId === selectedSessionId ? "page" : undefined}
                  onClick={() => {
                    if (chat.local && chat.sessionId) onSelect(chat.sessionId);
                  }}
                >
                  <SessionMark icon={session?.icon} agent={session?.harness ?? chat.harness} size={16} />
                  <span>{title}</span>
                </button>
              )}
            </WithFacts>
          );
        })}
      </div>
    </details>
  );
});

const SessionRow = memo(function SessionRow({
  entry,
  selected,
  onSelect,
}: {
  entry: PreparedSession;
  selected: boolean;
  onSelect(id: string): void;
}) {
  const { row, title, facts: rowFacts } = entry;
  return (
    <WithFacts facts={rowFacts}>
      {(facts) => (
        <button
          {...facts}
          type="button"
          data-chat={row.sessionId}
          aria-current={selected ? "page" : undefined}
          onClick={() => onSelect(row.sessionId)}
        >
          <SessionMark icon={row.icon} agent={row.harness} size={16} />
          <span>{title}</span>
        </button>
      )}
    </WithFacts>
  );
});

/// The workspaces and sessions that match `filter`; a new filter shows the first 60 again.
const SidebarRows = memo(function SidebarRows({
  sessions,
  workspaces,
  selected,
  onSelect,
  filter,
}: {
  sessions: AcpmuxSessionEntry[];
  workspaces?: BrowserWorkspaces;
  selected?: string;
  onSelect(id: string): void;
  filter: string;
}) {
  const t = useT();
  const [limit, setLimit] = useState({ filter, rows: 60 });
  const shown = limit.filter === filter ? limit.rows : 60;
  const needle = filter.trim().toLocaleLowerCase();
  const sessionById = useMemo(() => {
    const map = new Map<string, AcpmuxSessionEntry>();
    for (let i = 0; i < sessions.length; i += 1) {
      const row = sessions[i]!;
      map.set(row.sessionId, row);
    }
    return map;
  }, [sessions]);
  const linked = useMemo(() => linkedSessions(workspaces), [workspaces]);
  // Filter, sort, and pre-fold session fields once per snapshot so keystrokes run a single linear
  // scan without re-sorting or calling `toLocaleLowerCase()` per session.
  const preparedSessions = useMemo(() => {
    const rows: AcpmuxSessionEntry[] = [];
    for (let i = 0; i < sessions.length; i += 1) {
      const row = sessions[i]!;
      if (listed(row) && !linked.has(row.sessionId)) rows.push(row);
    }
    if (rows.length > 1) {
      let ordered = true;
      for (let i = 1; i < rows.length; i += 1) {
        if (compareSessions(rows[i - 1]!, rows[i]!) > 0) {
          ordered = false;
          break;
        }
      }
      if (!ordered) rows.sort(compareSessions);
    }
    const prepared: PreparedSession[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      const title = sessionTitle(row, t);
      prepared.push({
        row,
        title,
        titleLower: title.toLocaleLowerCase(),
        cwdLower: row.cwd ? row.cwd.toLocaleLowerCase() : "",
        peerLower: row.peer ? row.peer.toLocaleLowerCase() : "",
        facts: [{ value: title }, { value: row.peer ?? "" }, { value: row.cwd ?? "", code: true }],
      });
    }
    return prepared;
  }, [sessions, linked, t]);
  const matches = useMemo(() => {
    if (!needle) return preparedSessions;
    const matched: PreparedSession[] = [];
    for (let i = 0; i < preparedSessions.length; i += 1) {
      const entry = preparedSessions[i]!;
      if (
        entry.titleLower.includes(needle) ||
        (entry.cwdLower !== "" && entry.cwdLower.includes(needle)) ||
        (entry.peerLower !== "" && entry.peerLower.includes(needle))
      ) {
        matched.push(entry);
      }
    }
    return matched;
  }, [preparedSessions, needle]);
  const preparedWorkspaces = useMemo(() => {
    const base = prepareBrowserWorkspaces(
      workspaces,
      sessionById,
      (session) => sessionTitle(session, t),
      t("sidebar.newChat"),
    );
    const views = new Map<PreparedWorkspace<AcpmuxSessionEntry>, PreparedWorkspaceView>();
    for (let i = 0; i < base.length; i += 1) {
      const entry = base[i]!;
      const { workspace, heading } = entry;
      const facts: (HoverFact | false)[] = [
        { value: heading },
        !!workspace.title && workspace.title !== workspace.name && { value: workspace.name },
      ];
      const chats: PreparedWorkspaceView["chats"][number][] = [];
      for (let j = 0; j < entry.chats.length; j += 1) {
        const prepared = entry.chats[j]!;
        chats.push({
          prepared,
          facts: [{ value: prepared.title }, !prepared.chat.local && { value: prepared.chat.host }],
        });
      }
      views.set(entry, { entry, facts, chats });
    }
    return { base, views };
  }, [workspaces, sessionById, t]);
  const visibleWorkspaces = useMemo(
    () => filterPreparedWorkspaces(preparedWorkspaces.base, needle),
    [preparedWorkspaces, needle],
  );
  const noSessionsLabel = t("sidebar.noSessions");
  const visibleMatches = matches.length > shown ? matches.slice(0, shown) : matches;
  return (
    <>
      {workspaces && !workspaces.available && <output>{t("picker.unavailable")}</output>}
      {visibleWorkspaces.map((entry) => (
        <WorkspaceSection
          key={`${workspaces?.registryId}:${entry.workspace.id}`}
          view={preparedWorkspaces.views.get(entry)!}
          selectedSessionId={selected && entry.localSessionIds.has(selected) ? selected : undefined}
          onSelect={onSelect}
          noSessionsLabel={noSessionsLabel}
        />
      ))}
      <h2>{t("sidebar.sessions")}</h2>
      {!matches.length && !visibleWorkspaces.length && <p>{t(filter ? "sidebar.noMatches" : "sidebar.noSessions")}</p>}
      {visibleMatches.map((entry) => (
        <SessionRow
          key={entry.row.sessionId}
          entry={entry}
          selected={entry.row.sessionId === selected}
          onSelect={onSelect}
        />
      ))}
      {matches.length > shown && (
        <button type="button" onClick={() => setLimit({ filter, rows: shown + 60 })}>
          {t("backgroundTasks.showMore")}
        </button>
      )}
    </>
  );
});
