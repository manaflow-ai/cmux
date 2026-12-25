/// The person's cmux NEXT workspaces as acpmux reads them from the app for an enrolled browser
/// (`_acpmux/browser_workspaces`, cmux-tui/crates/acpmux/src/server/browser_workspaces.rs).

/// One agent chat tab in a workspace. `local`: the chat runs on the acpmux this browser reached, so
/// `sessionId` opens it here; a chat on another machine is shown but not opened.
export type BrowserWorkspaceChat = {
  tabId: string;
  sessionId?: string;
  local: boolean;
  title: string;
  host: string;
  harness?: string;
};

export type BrowserWorkspace = {
  id: string;
  name: string;
  title?: string | null;
  chats: BrowserWorkspaceChat[];
};

/// `available: false`: no app daemon answered (no source set, or it did not answer in time).
/// `truncated`: the reply stopped at its byte budget before the last workspace.
export type BrowserWorkspaces = {
  available: boolean;
  registryId?: string | null;
  workspaces: BrowserWorkspace[];
  truncated?: boolean;
};

/// One chat prepared for rendering and fast repeated filtering in the browser sidebar.
export type PreparedWorkspaceChat<S> = {
  chat: BrowserWorkspaceChat;
  session: S | undefined;
  /** Resolved title used for display (`rawTitle || newChatLabel`). */
  title: string;
};

/// One workspace with pre-resolved chats and pre-folded search terms so keystrokes scan without
/// allocating temporary arrays or re-running `toLocaleLowerCase()`.
export type PreparedWorkspace<S> = {
  workspace: BrowserWorkspace;
  heading: string;
  chats: readonly PreparedWorkspaceChat<S>[];
  localSessionIds: ReadonlySet<string>;
  searchTerms: readonly string[];
};

/// The chats a workspace already shows, so the flat session list leaves them out.
export function linkedSessions(workspaces: BrowserWorkspaces | undefined): Set<string> {
  const linked = new Set<string>();
  for (const workspace of workspaces?.workspaces ?? []) {
    for (const chat of workspace.chats) {
      if (chat.local && chat.sessionId) linked.add(chat.sessionId);
    }
  }
  return linked;
}

/// The workspaces whose name, title or one of whose chat titles holds `needle` (lowercased); every
/// workspace when `needle` is empty. `chatTitle` names a chat as the sidebar shows it.
export function matchingWorkspaces(
  workspaces: BrowserWorkspaces | undefined,
  needle: string,
  chatTitle: (chat: BrowserWorkspaceChat) => string,
): BrowserWorkspace[] {
  const rows = workspaces?.workspaces ?? [];
  if (!needle) return rows;
  const matched: BrowserWorkspace[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const workspace = rows[i]!;
    if (
      workspace.name.toLocaleLowerCase().includes(needle) ||
      (workspace.title ? workspace.title.toLocaleLowerCase().includes(needle) : false)
    ) {
      matched.push(workspace);
      continue;
    }
    const chats = workspace.chats;
    for (let j = 0; j < chats.length; j += 1) {
      const title = chatTitle(chats[j]!);
      if (title && title.toLocaleLowerCase().includes(needle)) {
        matched.push(workspace);
        break;
      }
    }
  }
  return matched;
}

/// Pre-resolves each workspace's chats and folds all searchable text once per snapshot, so
/// per-keystroke filtering needs no `toLocaleLowerCase()` calls or per-workspace array spreads.
export function prepareBrowserWorkspaces<S>(
  workspaces: BrowserWorkspaces | undefined,
  sessionById: ReadonlyMap<string, S>,
  titleForSession: (session: S) => string,
  newChatLabel: string,
): PreparedWorkspace<S>[] {
  const rows = workspaces?.workspaces ?? [];
  const prepared: PreparedWorkspace<S>[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const workspace = rows[i]!;
    const searchTerms: string[] = [];
    if (workspace.name) searchTerms.push(workspace.name.toLocaleLowerCase());
    if (workspace.title) searchTerms.push(workspace.title.toLocaleLowerCase());
    const localSessionIds = new Set<string>();
    const chats: PreparedWorkspaceChat<S>[] = [];
    for (let j = 0; j < workspace.chats.length; j += 1) {
      const chat = workspace.chats[j]!;
      const session = chat.local && chat.sessionId ? sessionById.get(chat.sessionId) : undefined;
      if (chat.local && chat.sessionId) localSessionIds.add(chat.sessionId);
      const rawTitle = session ? titleForSession(session) : chat.title;
      if (rawTitle) searchTerms.push(rawTitle.toLocaleLowerCase());
      chats.push({ chat, session, title: rawTitle || newChatLabel });
    }
    prepared.push({
      workspace,
      heading: workspace.title || workspace.name,
      chats,
      localSessionIds,
      searchTerms,
    });
  }
  return prepared;
}

/// Filters `prepared` workspaces by an already-lowercased `needle`, preserving snapshot order.
export function filterPreparedWorkspaces<S>(
  prepared: readonly PreparedWorkspace<S>[],
  needle: string,
): readonly PreparedWorkspace<S>[] {
  if (!needle) return prepared;
  const matched: PreparedWorkspace<S>[] = [];
  for (let i = 0; i < prepared.length; i += 1) {
    const entry = prepared[i]!;
    const terms = entry.searchTerms;
    for (let j = 0; j < terms.length; j += 1) {
      if (terms[j]!.includes(needle)) {
        matched.push(entry);
        break;
      }
    }
  }
  return matched;
}
