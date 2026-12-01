import { memo, startTransition, useMemo, useState } from "react";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { SessionMark } from "../../shared/AgentMark";
import { WithFacts } from "../chips/FactsHoverCard";
import { useT } from "../i18n";
import { activityTime, listed, sessionTitle, type AcpmuxSessionEntry } from "../sessionList";
import { signOutBrowserDevice } from "../browserDevice";
import { Button } from "../../../ui/Button";
import { linkedSessions, matchingWorkspaces, type BrowserWorkspaceChat, type BrowserWorkspaces } from "./workspaces";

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
  const sessionById = useMemo(() => new Map(sessions.map((row) => [row.sessionId, row])), [sessions]);
  const linked = useMemo(() => linkedSessions(workspaces), [workspaces]);
  const matches = useMemo(
    () =>
      sessions
        .filter(listed)
        .filter((row) => !linked.has(row.sessionId))
        .filter(
          (row) =>
            !needle ||
            [sessionTitle(row, t), row.cwd, row.peer].some((part) => part?.toLocaleLowerCase().includes(needle)),
        )
        .sort((a, b) => Number(!!b.pinned) - Number(!!a.pinned) || (activityTime(b) ?? 0) - (activityTime(a) ?? 0)),
    [sessions, linked, needle, t],
  );
  const chatSession = (chat: BrowserWorkspaceChat) =>
    chat.local && chat.sessionId ? sessionById.get(chat.sessionId) : undefined;
  const chatTitle = (chat: BrowserWorkspaceChat) => {
    const session = chatSession(chat);
    return session ? sessionTitle(session, t) : chat.title;
  };
  const visibleWorkspaces = matchingWorkspaces(workspaces, needle, chatTitle);
  return (
    <>
      {workspaces && !workspaces.available && <output>{t("picker.unavailable")}</output>}
      {visibleWorkspaces.map((workspace) => (
        <details key={`${workspaces?.registryId}:${workspace.id}`} data-workspace={workspace.id} open>
          {/* Its text is cut with an ellipsis: the whole title, and the name when it differs, show on the
              hover card (a tooltip names only a control that shows no text). */}
          <WithFacts
            facts={[
              { value: workspace.title || workspace.name },
              !!workspace.title && workspace.title !== workspace.name && { value: workspace.name },
            ]}
          >
            {(facts) => <summary {...facts}>{workspace.title || workspace.name}</summary>}
          </WithFacts>
          <div className="acpmux-browser-workspace-chats">
            {!workspace.chats.length && <p>{t("sidebar.noSessions")}</p>}
            {workspace.chats.map((chat) => {
              const session = chatSession(chat);
              const title = chatTitle(chat) || t("sidebar.newChat");
              // Another machine's chat cannot open here, but it stays hoverable and focusable for its
              // card (aria-disabled, not disabled, which takes neither); the click does nothing.
              return (
                <WithFacts key={chat.tabId} facts={[{ value: title }, !chat.local && { value: chat.host }]}>
                  {(facts) => (
                    <button
                      {...facts}
                      type="button"
                      data-chat={chat.sessionId}
                      data-tab={chat.tabId}
                      aria-disabled={!chat.local || !chat.sessionId || undefined}
                      aria-current={chat.local && chat.sessionId === selected ? "page" : undefined}
                      onClick={() => {
                        if (chat.local && chat.sessionId) onSelect(chat.sessionId);
                      }}
                    >
                      <SessionMark icon={session?.icon} agent={session?.harness ?? chat.harness} size={16} tint />
                      <span>{title}</span>
                    </button>
                  )}
                </WithFacts>
              );
            })}
          </div>
        </details>
      ))}
      <h2>{t("sidebar.sessions")}</h2>
      {!matches.length && !visibleWorkspaces.length && <p>{t(filter ? "sidebar.noMatches" : "sidebar.noSessions")}</p>}
      {matches.slice(0, shown).map((row) => (
        <WithFacts
          key={row.sessionId}
          facts={[{ value: sessionTitle(row, t) }, { value: row.peer ?? "" }, { value: row.cwd ?? "", code: true }]}
        >
          {(facts) => (
            <button
              {...facts}
              type="button"
              data-chat={row.sessionId}
              aria-current={row.sessionId === selected ? "page" : undefined}
              onClick={() => onSelect(row.sessionId)}
            >
              <SessionMark icon={row.icon} agent={row.harness} size={16} tint />
              <span>{sessionTitle(row, t)}</span>
            </button>
          )}
        </WithFacts>
      ))}
      {matches.length > shown && (
        <button type="button" onClick={() => setLimit({ filter, rows: shown + 60 })}>
          {t("backgroundTasks.showMore")}
        </button>
      )}
    </>
  );
});
