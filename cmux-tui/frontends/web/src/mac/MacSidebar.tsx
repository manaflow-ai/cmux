import { useMemo, useState } from "react";
import { Icon } from "./icons";
import type { MacRow, MacState, Mark } from "./session";
import { m } from "./strings";
import { visibleRows } from "./view";

export function MarkView({ mark }: { mark?: Mark }) {
  if (mark === "attention")
    return (
      <span className="mark attention">
        <Icon name="info" size={16} />
      </span>
    );
  if (mark === "unread") return <span className="mark unread" />;
  if (mark === "working") return <span className="mark spinner" />;
  return null;
}

const FOLDS = "cmux.web.folds";
function savedFolds(): Record<string, boolean> {
  try {
    return JSON.parse(localStorage.getItem(FOLDS) ?? "{}") as Record<string, boolean>;
  } catch {
    return {};
  }
}

interface MacSidebarProps {
  state: MacState;
  selected: string | null;
  canBack: boolean;
  canForward: boolean;
  onToggle(): void;
  onBack(): void;
  onForward(): void;
  onNew(): void;
  onCloudNew(): void;
  onCloudLink(): void;
  onSignOut(): void;
  onHome(): void;
  onSelect(key: string): void;
  onMenu(key: string): void;
}

export function MacSidebar(props: MacSidebarProps) {
  const { state, selected } = props;
  // Folds stay in this browser: folding here must not fold the Mac's sidebar.
  const [folded, setFolded] = useState(savedFolds);
  const [searching, setSearching] = useState(false);
  const [query, setQuery] = useState("");
  const rows = useMemo(
    () => visibleRows(state.rows, state.workspaces, folded, searching ? query : ""),
    [state.rows, state.workspaces, folded, searching, query],
  );
  const colors = useMemo(
    () => new Map(state.rows.flatMap((row) => (row.type === "group" ? [[row.id, row.color ?? "none"] as const] : []))),
    [state.rows],
  );

  const draw = (row: MacRow) => {
    if (row.type === "header") {
      const link = row.cloud ? state.cloud?.state : undefined;
      return (
        <div className="section-header" key={row.id}>
          <span className="title">{row.title}</span>
          {link === "connecting" && <MarkView mark="working" />}
          {(link === "signin" || link === "down") && (
            <button type="button" className="section-link" onClick={props.onCloudLink}>
              {m(link === "signin" ? "cloudSignIn" : "retry")}
            </button>
          )}
          {link === "up" && (
            <button type="button" aria-label={m("newCloudWorkspace")} onClick={props.onCloudNew}>
              <Icon name="add" size={16} />
            </button>
          )}
        </div>
      );
    }
    if (row.type === "home")
      return (
        <button type="button" className="row" key={row.id} aria-current={selected === "home"} onClick={props.onHome}>
          <span className="lead">
            <Icon name="home" />
          </span>
          <span className="title">{m("chief")}</span>
        </button>
      );
    if (row.type === "group") {
      const closed = folded[row.id] ?? row.collapsed;
      return (
        <button
          type="button"
          className="row group"
          key={row.id}
          data-color={row.color ?? "none"}
          aria-expanded={!closed}
          onClick={() => {
            const next = { ...folded, [row.id]: !closed };
            setFolded(next);
            try {
              localStorage.setItem(FOLDS, JSON.stringify(next));
            } catch {
              // Private browsing: the fold lasts until the page closes.
            }
          }}
        >
          {row.pinned && (
            <span className="lead">
              <Icon name="pin" />
            </span>
          )}
          <span className="title">{row.name || m("untitled")}</span>
          {row.mark && row.mark !== "unread" ? (
            <MarkView mark={row.mark} />
          ) : (
            closed && (
              <span className="mark">
                <Icon name="chevron" size={14} />
              </span>
            )
          )}
        </button>
      );
    }
    const workspace = state.workspaces.get(row.key);
    if (!workspace) return null;
    return (
      <button
        type="button"
        className={`row${row.group ? " member" : ""}`}
        key={row.id}
        data-color={row.group ? colors.get(row.group) : undefined}
        aria-current={selected === row.key}
        onClick={() => props.onSelect(row.key)}
        onContextMenu={(event) => {
          event.preventDefault();
          props.onMenu(row.key);
        }}
      >
        {row.pinned && !row.group && (
          <span className="lead">
            <Icon name="pin" />
          </span>
        )}
        {workspace.color && <span className="swatch" data-color={workspace.color} />}
        <span className="title">{workspace.name || m("untitled")}</span>
        <MarkView mark={workspace.mark} />
      </button>
    );
  };

  return (
    <aside className="sidebar" aria-label={m("toggleSidebar")}>
      <div className="toolbar">
        <button type="button" aria-label={m("toggleSidebar")} onClick={props.onToggle}>
          <Icon name="sidebar" size={18} />
        </button>
        <button type="button" aria-label={m("back")} disabled={!props.canBack} onClick={props.onBack}>
          <Icon name="back" size={18} />
        </button>
        <button type="button" aria-label={m("forward")} disabled={!props.canForward} onClick={props.onForward}>
          <Icon name="forward" size={18} />
        </button>
        <span className="spring" />
        <button type="button" aria-label={m("newWorkspace")} onClick={props.onNew}>
          <Icon name="add" size={18} />
        </button>
      </div>
      <nav className="rows">
        {rows.map(draw)}
        {searching && query.trim() && !rows.length && <p className="note">{m("noMatch")}</p>}
        {!searching && state.elsewhere > 0 && <p className="note">{m("elsewhere", { count: state.elsewhere })}</p>}
      </nav>
      <footer>
        {searching && (
          <input
            autoFocus
            type="search"
            value={query}
            placeholder={m("search")}
            aria-label={m("search")}
            onChange={(event) => setQuery(event.target.value)}
            onKeyDown={(event) => event.key === "Escape" && setSearching(false)}
          />
        )}
        <span className="spring" />
        {state.signedIn && (
          <button type="button" className="sign-out" onClick={() => confirm(m("signOutAsk")) && props.onSignOut()}>
            {m("signOut")}
          </button>
        )}
        <button
          type="button"
          aria-label={m("search")}
          aria-pressed={searching}
          onClick={() => {
            setSearching(!searching);
            setQuery("");
          }}
        >
          <Icon name={searching ? "close" : "search"} size={16} />
        </button>
      </footer>
    </aside>
  );
}
