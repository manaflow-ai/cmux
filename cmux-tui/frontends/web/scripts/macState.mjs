// Pure projection for the Mac web client: the daemon's tree and sidebar document
// (`sidebar-doc-v1`) to the small state a phone needs. No I/O (macState.test.ts).

const byOrder = (a, b) => ((a.order ?? "") < (b.order ?? "") ? -1 : (a.order ?? "") > (b.order ?? "") ? 1 : 0);

/** The mark at a row's right edge: attention wins, then unread, then a working program. */
export function tabMark(tab) {
  if (tab.attention || (tab.notification?.unread && tab.notification.level === "error")) return "attention";
  if (tab.notification?.unread) return "unread";
  return tab.program_status?.state === "working" ? "working" : null;
}

const MARK_RANK = { attention: 3, unread: 2, working: 1 };
export function strongestMark(marks) {
  return marks.reduce((best, mark) => ((MARK_RANK[mark] ?? 0) > (MARK_RANK[best] ?? 0) ? mark : best), null);
}

function projectTab(tab, titles) {
  const source = tab.conversation ?? {};
  const agent = source.agent_session;
  const kind =
    tab.kind === "pty"
      ? "terminal"
      : agent
        ? "chat"
        : source.page
          ? "page"
          : source.conversation
            ? "conversation"
            : "browser";
  const shown = tab.title_text || tab.title || "";
  const title = tab.name || (kind === "chat" && titles.get(tab.surface)) || (shown === "about:blank" ? "" : shown);
  return {
    surface: tab.surface,
    kind,
    title,
    ...(kind === "browser" && tab.url && tab.url !== "about:blank" ? { url: tab.url } : {}),
    ...(agent
      ? {
          harness: agent.harness ?? "",
          here: !String(agent.host ?? "").startsWith("chief:"),
          session: agent.session ?? null,
        }
      : {}),
    ...(source.page ? { page: source.page, route: source.route ?? "" } : {}),
    ...(tab.dead ? { dead: true } : {}),
    ...(tabMark(tab) ? { mark: tabMark(tab) } : {}),
  };
}

/** The host this Mac's own chat tabs name (`install:<id>`), for a chat tab made here; null when no
 * tab shows it yet. */
export function chatHost(tree) {
  const seen = new Map();
  for (const workspace of tree.workspaces ?? [])
    for (const screen of workspace.screens ?? [])
      for (const pane of screen.panes ?? [])
        for (const { conversation } of pane.tabs ?? []) {
          const { host, host_name } = conversation?.agent_session ?? {};
          if (!String(host ?? "").startsWith("install:")) continue;
          const entry = seen.get(host) ?? { host, count: 0 };
          entry.count += 1;
          if (host_name) entry.host_name = host_name;
          seen.set(host, entry);
        }
  const best = [...seen.values()].sort((a, b) => b.count - a.count)[0];
  return best ? { host: best.host, ...(best.host_name ? { host_name: best.host_name } : {}) } : null;
}

export function projectWorkspace(workspace, titles = new Map()) {
  const screens = (workspace.screens ?? []).map((screen) => ({
    id: screen.id,
    name: screen.name ?? "",
    layout: screen.layout,
    activePane: screen.active_pane ?? null,
    panes: (screen.panes ?? [])
      .filter((pane) => Array.isArray(pane.tabs))
      .map((pane) => ({
        id: pane.id,
        active: pane.active_tab ?? 0,
        tabs: pane.tabs.map((tab) => projectTab(tab, titles)),
      })),
  }));
  const tabs = screens.flatMap((screen) => screen.panes.flatMap((pane) => pane.tabs));
  const marks = tabs.map((tab) => tab.mark ?? null);
  if ((workspace.unread_count ?? 0) > 0 || workspace.marked_unread) marks.push("unread");
  return {
    id: workspace.id,
    key: workspace.resource_id,
    name: workspace.title || workspace.label || workspace.name || "",
    color: workspace.color ?? null,
    pinned: Boolean(workspace.pinned),
    mark: strongestMark(marks),
    screens,
  };
}

/** The sidebar's rows in the order the Mac draws them. Workspaces of other machines have no tree
 * here, so their rows are left out and counted in `elsewhere`. */
export function projectSidebar(doc, workspaces, sessionId) {
  const known = new Map(workspaces.map((workspace) => [workspace.key, workspace]));
  const children = new Map();
  for (const item of doc.items ?? []) {
    const slot = item.parent ? `p:${item.parent}` : `s:${item.section}`;
    if (!children.has(slot)) children.set(slot, []);
    children.get(slot).push(item);
  }
  for (const list of children.values()) list.sort(byOrder);
  const rows = [];
  const placed = new Set();
  let elsewhere = 0;
  const walk = (item, section, depth) => {
    const body = item.body ?? {};
    const pinned = section.kind?.type === "pinned" || item.extra?.pinned === true;
    if (body.type === "workspace") {
      const key = body.ref?.workspace_id;
      if (body.ref?.session_id !== sessionId || !known.has(key)) {
        elsewhere += 1;
        return;
      }
      placed.add(key);
      rows.push({
        type: "workspace",
        id: item.id,
        key,
        depth,
        pinned,
        archived: item.extra?.archived === true,
        ...(depth ? { group: item.parent } : {}),
      });
    } else if (body.type === "group") {
      const members = (children.get(`p:${item.id}`) ?? []).filter((member) =>
        known.has(member.body?.ref?.workspace_id),
      );
      const mark = strongestMark(members.map((member) => known.get(member.body.ref.workspace_id).mark));
      rows.push({
        type: "group",
        id: item.id,
        name: body.name ?? "",
        color: body.color ?? null,
        collapsed: body.collapsed === true,
        pinned,
        depth,
        mark,
      });
      for (const member of children.get(`p:${item.id}`) ?? []) walk(member, section, depth + 1);
    } else if (body.type === "app" && body.id === "cmux/home") {
      rows.push({ type: "home", id: item.id, depth });
    }
  };
  for (const section of [...(doc.sections ?? [])].sort(byOrder)) {
    const items = children.get(`s:${section.id}`) ?? [];
    const machine = section.kind?.type === "machine";
    if (machine && section.kind.session_id !== sessionId) {
      elsewhere += items.filter((item) => item.body?.type === "workspace").length;
      continue;
    }
    const start = rows.length;
    for (const item of items) walk(item, section, 0);
    if (machine && section.shows_title && section.title && rows.length > start)
      rows.splice(start, 0, { type: "header", id: section.id, title: section.title });
  }
  // A workspace the document does not hold yet (just made) still gets a row.
  for (const workspace of workspaces)
    if (!placed.has(workspace.key))
      rows.push({
        type: "workspace",
        id: `new-${workspace.key}`,
        key: workspace.key,
        depth: 0,
        pinned: false,
        archived: false,
      });
  return { rows, elsewhere };
}

/** Only what changed since `sent` (key to JSON), so a busy session costs a phone little. */
export function diffState(sent, state) {
  const changed = [];
  const seen = new Set();
  for (const workspace of state.workspaces) {
    const json = JSON.stringify(workspace);
    seen.add(workspace.key);
    if (sent.get(workspace.key) !== json) {
      sent.set(workspace.key, json);
      changed.push(workspace);
    }
  }
  const removed = [...sent.keys()].filter((key) => !key.startsWith("#") && !seen.has(key));
  for (const key of removed) sent.delete(key);
  const sidebar = JSON.stringify(state.sidebar);
  const sidebarChanged = sent.get("#sidebar") !== sidebar;
  sent.set("#sidebar", sidebar);
  if (!changed.length && !removed.length && !sidebarChanged) return null;
  return { t: "state", changed, removed, ...(sidebarChanged ? { sidebar: state.sidebar } : {}) };
}

const id = (value) => Number.isSafeInteger(value) && value >= 0;
const text = (value, max) => typeof value === "string" && value.length <= max;
const folder = (value) => text(value, 4096) && value.startsWith("/");

/** The session commands a browser may send: everything else is refused, because the session socket
 * itself would also accept shutdown, credential and pairing commands. */
export const COMMANDS = {
  "new-tab": (a) => (id(a.pane) ? { pane: a.pane } : null),
  "new-workspace": () => ({}),
  split: (a) => (id(a.pane) && ["right", "down"].includes(a.dir) ? { pane: a.pane, dir: a.dir } : null),
  "close-surface": (a) => (id(a.surface) ? { surface: a.surface } : null),
  "close-workspace": (a) => (id(a.workspace) ? { workspace: a.workspace } : null),
  "rename-workspace": (a) =>
    id(a.workspace) && text(a.name, 200) && a.name.trim() ? { workspace: a.workspace, name: a.name.trim() } : null,
  "rename-surface": (a) => (id(a.surface) && text(a.name, 200) ? { surface: a.surface, name: a.name.trim() } : null),
  "ack-tab-notifications": (a) => (id(a.surface) ? { surface: a.surface } : null),
  "new-chat": (a, host) =>
    id(a.pane) && host ? { cmd: "new-conversation-tab", pane: a.pane, agent_session: host } : null,
  // An empty chat tab starts as cmux on a phone starts it (`agent-session-start-app-tab-v1`): the
  // Mac's own defaults, in the workspace's folder, which the person must have trusted.
  "start-chat": (a, host) =>
    id(a.surface) && host ? { cmd: "agent-session-start", surface: a.surface, app_host: host.host } : null,
  "first-message": (a) =>
    id(a.surface) && text(a.text, 1 << 19) && a.text.trim() && /^[\w-]{8,64}$/.test(a.prompt ?? "")
      ? { cmd: "agent-session-prompt", surface: a.surface, prompt_id: a.prompt, text: a.text }
      : null,
  "trust-folder": (a, host) =>
    id(a.surface) && host && folder(a.cwd)
      ? { cmd: "agent-session-trust", surface: a.surface, app_host: host.host, cwd: a.cwd, level: "trusted" }
      : null,
};

export function allowedCommand(cmd, args, host = null) {
  const check = Object.hasOwn(COMMANDS, cmd) ? COMMANDS[cmd] : null;
  const params = check?.(args ?? {}, host);
  return params ? { cmd, ...params } : null;
}

/** Who may use the page. `tailscale serve` sets the login header and strips a caller's own copy;
 * a tagged node or a Funnel visitor has none. A WebSocket must also come from this very page. */
export function admits({ login, origin, upgrade }, { logins, origins }) {
  if (!login || !logins.includes(login.toLowerCase())) return false;
  return upgrade ? origins.includes(origin) : true;
}

const PALETTE = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"];

/** A Ghostty theme file as the terminal's theme object. */
export function parseTheme(source) {
  const names = {
    background: "background",
    foreground: "foreground",
    "cursor-color": "cursor",
    "cursor-text": "cursorAccent",
    "selection-background": "selectionBackground",
    "selection-foreground": "selectionForeground",
  };
  const theme = {};
  for (const line of source.split("\n")) {
    const match = /^\s*([a-z-]+)\s*=\s*(?:(\d+)\s*=\s*)?(#[0-9a-fA-F]{6})\s*$/.exec(line);
    if (!match) continue;
    const [, key, index, color] = match;
    if (key === "palette" && Number(index) < 16) {
      const name = PALETTE[Number(index) % 8];
      theme[Number(index) < 8 ? name : `bright${name[0].toUpperCase()}${name.slice(1)}`] = color;
    } else if (Object.hasOwn(names, key)) theme[names[key]] = color;
  }
  return theme;
}

/** The whole-screen replay in an attach event. A resize names its bytes `replay` (`data` from an
 * older daemon), the first state `data` (cmux-tui/spec/events.md). */
export function replayOf(event) {
  if (event.event !== "vt-state" && event.event !== "resized") return null;
  return { cols: event.cols, rows: event.rows, data: event.replay ?? event.data ?? "" };
}

/** The chat records the page draws. cmux refuses the whole request for one name with a slash, so the
 * ACP method names ("session/prompt") cannot be here. */
export const CHAT_KINDS = [
  "user_message",
  "agent_message_chunk",
  "tool_call",
  "tool_call_update",
  "turn_started",
  "turn_end",
  "turn_result",
  "stopped",
];
