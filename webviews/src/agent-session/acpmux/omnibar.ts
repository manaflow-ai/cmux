import type { TabKind } from "./newTabModel";
import type { HarnessIconSpec } from "../shared/harnessIcons";

/// What the omnibar can suggest besides the typed text: the window's open tabs and
/// workspaces (jumping to one beats opening a duplicate), recent sessions, folders,
/// commands and browser history. The host sends it with the new tab page.
export type OmnibarContext = {
  /// `icon`: a browser tab's or page's favicon, a `data:image/` URL from the host.
  tabs: { id: string; kind: TabKind; title: string; detail?: string; workspace?: string; icon?: string }[];
  workspaces: { id: string; name: string; detail?: string }[];
  sessions: { sessionId: string; title: string; harness?: string; icon?: HarnessIconSpec; detail?: string }[];
  folders: string[];
  commands: string[];
  history: { url: string; title?: string; icon?: string }[];
  /// Every Commands palette (Cmd-Shift-P) action the host can run here (`app.action`), in the
  /// palette's order: `detail` is its palette section, `keycaps` its shortcut.
  actions?: OmnibarAction[];
  /// The Commands palette's pick history (its FrecencyStore) by usage key (`tab:ID`, `workspace:ID`,
  /// `action:ID`): each key's decayed use count. The bar orders matches of one kind by it, as the
  /// palette does (cmuxterm-hq lenses slack-firefox-frecency.md).
  uses?: Record<string, number>;
  /// This Mac's browser profiles, in their order (Default first), when the host opens an address in
  /// a profile the page names (`tab.open` `profile` / `newProfile`). Unset: the page offers no
  /// profile rows.
  profiles?: OmnibarProfile[];
};

/// The most pick-history keys accepted from the host (AgentPaneOmnibar.maximumUses).
export const MAX_NEW_TAB_USES = 200;

/// Reads the host's pick history, keeping finite positive counts only.
export function omnibarUses(value: unknown): Record<string, number> | undefined {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return undefined;
  const record = value as Record<string, unknown>;
  const entries: [string, number][] = [];
  for (const key in record) {
    if (!Object.hasOwn(record, key)) continue;
    const count = record[key];
    if (typeof count === "number" && Number.isFinite(count) && count > 0) entries.push([key, count]);
  }
  if (entries.length === 0) return undefined;
  if (entries.length > 1) entries.sort((a, b) => b[1] - a[1]);
  const limit = entries.length < MAX_NEW_TAB_USES ? entries.length : MAX_NEW_TAB_USES;
  const out = Object.create(null) as Record<string, number>;
  for (let i = 0; i < limit; i += 1) {
    const entry = entries[i]!;
    out[entry[0]] = entry[1];
  }
  return out;
}

/// One browser profile the page can open an address in: its id (`default` or a UUID), the name the
/// person gave it and its color name (`blue`), if any.
export type OmnibarProfile = { id: string; name: string; color?: string };

/// The most browser profiles accepted from the host.
export const MAX_NEW_TAB_PROFILES = 200;

/// One Commands palette action the host offers the bar (CmuxNextPalette PaletteCommandEntry).
export type OmnibarAction = {
  id: string;
  title: string;
  detail?: string;
  keywords: string[];
  keycaps?: string[];
  symbol?: string;
};

/// The most action rows accepted from the host: every palette action fits (AgentPaneOmnibar.maximumActions).
export const MAX_NEW_TAB_ACTIONS = 2000;

export const EMPTY_OMNIBAR: OmnibarContext = {
  tabs: [],
  workspaces: [],
  sessions: [],
  folders: [],
  commands: [],
  history: [],
};

/// Maximum entries accepted from the host for each NewTab source.
export const MAX_NEW_TAB_ENTRIES = 40;

const TAB_KINDS = new Set(["terminal", "browser", "agent"]);
const UNICODE_WS = /\s/;

const string = (value: unknown) => (typeof value === "string" && value ? value : undefined);
/// A favicon the host sent: an inline image only (the page's CSP allows `img-src data:`).
function iconUrl(value: unknown): string | undefined {
  const text = string(value);
  return text?.startsWith("data:image/") ? text : undefined;
}
function stringList(list: unknown): string[] {
  if (!Array.isArray(list)) return [];
  const out: string[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const item = list[i];
    if (typeof item === "string" && item) out.push(item);
  }
  return out;
}
function cappedStrings(list: unknown, cap: number): string[] {
  if (!Array.isArray(list)) return [];
  const out: string[] = [];
  for (let i = 0; i < list.length && out.length < cap; i += 1) {
    const item = list[i];
    if (typeof item === "string" && item) out.push(item);
  }
  return out;
}

/// Reads the handshake's `newTab.omnibar`, dropping entries without the fields a row needs.
export function omnibarContext(value: unknown): OmnibarContext | undefined {
  if (typeof value !== "object" || value === null) return undefined;
  const object = value as Record<string, unknown>;

  const tabs: OmnibarContext["tabs"] = [];
  if (Array.isArray(object.tabs)) {
    const seen = new Set<string>();
    for (let i = 0; i < object.tabs.length && tabs.length < MAX_NEW_TAB_ENTRIES; i += 1) {
      const raw = object.tabs[i];
      if (typeof raw !== "object" || raw === null) continue;
      const tab = raw as Record<string, unknown>;
      const id = string(tab.id);
      const title = string(tab.title);
      // A row needs a place to go: never a New Tab page's `about:blank`, never a tab listed twice.
      if (!id || !title || title === "about:blank" || !TAB_KINDS.has(tab.kind as string) || seen.has(id)) continue;
      seen.add(id);
      const detail = string(tab.detail);
      const workspace = string(tab.workspace);
      const fav = iconUrl(tab.icon);
      tabs.push({
        id,
        kind: tab.kind as TabKind,
        title,
        ...(detail ? { detail } : {}),
        ...(workspace ? { workspace } : {}),
        ...(fav ? { icon: fav } : {}),
      });
    }
  }

  const workspaces: OmnibarContext["workspaces"] = [];
  if (Array.isArray(object.workspaces)) {
    for (let i = 0; i < object.workspaces.length && workspaces.length < MAX_NEW_TAB_ENTRIES; i += 1) {
      const raw = object.workspaces[i];
      if (typeof raw !== "object" || raw === null) continue;
      const workspace = raw as Record<string, unknown>;
      const id = string(workspace.id);
      const name = string(workspace.name);
      if (!id || !name) continue;
      const detail = string(workspace.detail);
      workspaces.push({ id, name, ...(detail ? { detail } : {}) });
    }
  }

  const history: OmnibarContext["history"] = [];
  if (Array.isArray(object.history)) {
    for (let i = 0; i < object.history.length && history.length < MAX_NEW_TAB_ENTRIES; i += 1) {
      const raw = object.history[i];
      if (typeof raw !== "object" || raw === null) continue;
      const entry = raw as Record<string, unknown>;
      const url = string(entry.url);
      if (!url) continue;
      const title = string(entry.title);
      const fav = iconUrl(entry.icon);
      history.push({ url, ...(title ? { title } : {}), ...(fav ? { icon: fav } : {}) });
    }
  }

  const uses = omnibarUses(object.uses);
  return {
    tabs,
    workspaces,
    sessions: [],
    folders: cappedStrings(object.folders, MAX_NEW_TAB_ENTRIES),
    commands: cappedStrings(object.commands, MAX_NEW_TAB_ENTRIES),
    history,
    actions: omnibarActions(object.actions),
    ...(uses ? { uses } : {}),
    ...(Array.isArray(object.profiles) ? { profiles: omnibarProfiles(object.profiles) } : {}),
  };
}

/// Reads the host's browser profiles, dropping one without an id or a name.
export function omnibarProfiles(value: unknown): OmnibarProfile[] {
  if (!Array.isArray(value)) return [];
  const seen = new Set<string>();
  const out: OmnibarProfile[] = [];
  for (let i = 0; i < value.length && out.length < MAX_NEW_TAB_PROFILES; i += 1) {
    const raw = value[i];
    if (typeof raw !== "object" || raw === null) continue;
    const profile = raw as Record<string, unknown>;
    const id = string(profile.id);
    const name = string(profile.name);
    if (!id || !name || seen.has(id)) continue;
    seen.add(id);
    const color = string(profile.color);
    out.push({ id, name, ...(color ? { color } : {}) });
  }
  return out;
}

/// Reads the host's palette actions, dropping one without an id or a title.
export function omnibarActions(value: unknown): OmnibarAction[] {
  if (!Array.isArray(value)) return [];
  const out: OmnibarAction[] = [];
  for (let i = 0; i < value.length && out.length < MAX_NEW_TAB_ACTIONS; i += 1) {
    const raw = value[i];
    if (typeof raw !== "object" || raw === null) continue;
    const action = raw as Record<string, unknown>;
    const id = string(action.id);
    const title = string(action.title);
    if (!id || !title) continue;
    const detail = string(action.detail);
    const keycaps = stringList(action.keycaps);
    const symbol = string(action.symbol);
    out.push({
      id,
      title,
      keywords: stringList(action.keywords),
      ...(detail ? { detail } : {}),
      ...(keycaps.length ? { keycaps } : {}),
      ...(symbol ? { symbol } : {}),
    });
  }
  return out;
}

export type OmnibarRow =
  | { type: "tab"; id: string; kind: TabKind; title: string; detail?: string; icon?: string }
  | { type: "workspace"; id: string; title: string; detail?: string }
  | { type: "session"; id: string; title: string; harness?: string; sessionIcon?: HarnessIconSpec; detail?: string }
  | { type: "folder"; path: string }
  | { type: "command"; command: string }
  | { type: "history"; url: string; title?: string; icon?: string }
  /// The typed text as the selected kind: run it, open or search it.
  | { type: "run"; text: string }
  | { type: "open"; text: string }
  /// Always last: the text as a prompt to the agent.
  | { type: "ask"; text: string };

/// How many rows the empty bar shows per source, and the cap while typing.
const EMPTY_COUNTS = { tabs: 4, workspaces: 3, sessions: 3, folders: 2, commands: 2, history: 3 };
export const MAX_ROWS = 9;

/// How well `text` matches `query`: 3 for a prefix, 2 for a word start, 1 anywhere, 0 none.
export function matchScore(query: string, ...texts: (string | undefined)[]): number {
  const needle = query.trim().toLowerCase();
  if (!needle) return 0;
  let best = 0;
  for (const text of texts) {
    best = Math.max(best, foldedScore(needle, text?.toLowerCase()));
    if (best === 3) return 3;
  }
  return best;
}

/// ``matchScore`` for a needle and a text both already trimmed and lowercased: a list folded once
/// (``foldedTexts``) scores each key without lowercasing every entry again.
// perf-hot: 1ms new-tab-omnibar-keystroke
export function isWordBoundaryBefore(hay: string, idx: number): boolean {
  const c = hay.charCodeAt(idx);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) {
    return c === 47 || c === 46 || c === 95 || c === 58 || c === 64 || c === 35 || c === 45;
  }
  return UNICODE_WS.test(hay[idx]!);
}

export function foldedScore(needle: string, hay: string | undefined): number {
  if (!hay || !needle) return 0;
  const at = hay.indexOf(needle);
  if (at === 0) return 3;
  if (at < 0) return 0;
  return isWordBoundaryBefore(hay, at - 1) ? 2 : 1;
}

const folded = new WeakMap<object, Map<string, unknown>>();

/// `fold(list)` once per list and `shape`: the omnibar's lists are new objects only when the host
/// sends new ones, so every key between reads the same folded copy. `shape` names the fold, so one
/// list folded two ways keeps both.
export function foldedTexts<T extends object, F>(list: T, shape: string, fold: (list: T) => F): F {
  let shapes = folded.get(list);
  if (!shapes) folded.set(list, (shapes = new Map()));
  const known = shapes.get(shape) as F | undefined;
  if (known !== undefined) return known;
  const made = fold(list);
  shapes.set(shape, made);
  return made;
}

/// The rows under the bar. Empty: where you can go (open tabs and workspaces first),
/// then what you did recently. Typed: the text as the selected kind, the matches from
/// every source best first, and "Ask <agent>" last. Agent text has no separate first row:
/// the last row is what Enter does.
function tabDetail(workspace: string | undefined, detail: string | undefined): string | undefined {
  if (workspace && detail) return `${workspace} · ${detail}`;
  return workspace || detail || undefined;
}

export function stripUrlPrefix(url: string): string {
  let start = 0;
  if (url.startsWith("https://")) start = 8;
  else if (url.startsWith("http://")) start = 7;
  else return url;
  if (url.startsWith("www.", start)) start += 4;
  return url.slice(start);
}

function bestOfTwoFolded(needle: string, a: string | undefined, b: string | undefined): number {
  const s1 = a ? foldedScore(needle, a) : 0;
  if (s1 === 3 || !b) return s1;
  const s2 = foldedScore(needle, b);
  return s2 > s1 ? s2 : s1;
}

export function omnibarRows(query: string, kind: TabKind, context: OmnibarContext): OmnibarRow[] {
  const text = query.trim();
  if (!text) {
    const out: OmnibarRow[] = [];
    const nTabs = Math.min(context.tabs.length, EMPTY_COUNTS.tabs);
    for (let i = 0; i < nTabs; i += 1) {
      const tab = context.tabs[i]!;
      const detail = tabDetail(tab.workspace, tab.detail);
      out.push({
        type: "tab",
        id: tab.id,
        kind: tab.kind,
        title: tab.title,
        ...(detail ? { detail } : {}),
        ...(tab.icon ? { icon: tab.icon } : {}),
      });
    }
    const nWs = Math.min(context.workspaces.length, EMPTY_COUNTS.workspaces);
    for (let i = 0; i < nWs; i += 1) {
      const workspace = context.workspaces[i]!;
      out.push({
        type: "workspace",
        id: workspace.id,
        title: workspace.name,
        ...(workspace.detail ? { detail: workspace.detail } : {}),
      });
    }
    const nSess = Math.min(context.sessions.length, EMPTY_COUNTS.sessions);
    for (let i = 0; i < nSess; i += 1) {
      const session = context.sessions[i]!;
      out.push({
        type: "session",
        id: session.sessionId,
        title: session.title,
        ...(session.harness ? { harness: session.harness } : {}),
        ...(session.icon ? { sessionIcon: session.icon } : {}),
        ...(session.detail ? { detail: session.detail } : {}),
      });
    }
    const nFolders = Math.min(context.folders.length, EMPTY_COUNTS.folders);
    for (let i = 0; i < nFolders; i += 1) out.push({ type: "folder", path: context.folders[i]! });
    const nCmds = Math.min(context.commands.length, EMPTY_COUNTS.commands);
    for (let i = 0; i < nCmds; i += 1) out.push({ type: "command", command: context.commands[i]! });
    const nHist = Math.min(context.history.length, EMPTY_COUNTS.history);
    for (let i = 0; i < nHist; i += 1) {
      const entry = context.history[i]!;
      out.push({
        type: "history",
        url: entry.url,
        ...(entry.title ? { title: entry.title } : {}),
        ...(entry.icon ? { icon: entry.icon } : {}),
      });
    }
    return out;
  }

  // Open things rank above things to open, at the same match strength.
  const needle = text.toLowerCase();
  const cmdWeight = kind === "terminal" ? 0.35 : 0.2;
  const histWeight = kind === "browser" ? 0.35 : 0.1;
  const scored: { row: OmnibarRow; score: number }[] = [];

  if (context.tabs.length > 0) {
    const foldedTabs = foldedTexts(context.tabs, "omnibarTabs", (list) =>
      list.map((tab) => {
        const detail = tabDetail(tab.workspace, tab.detail);
        return {
          titleLower: tab.title.toLowerCase(),
          detail,
          detailLower: detail?.toLowerCase(),
        };
      }),
    );
    for (let i = 0; i < context.tabs.length; i += 1) {
      const f = foldedTabs[i]!;
      const score = bestOfTwoFolded(needle, f.titleLower, f.detailLower);
      if (score > 0) {
        const tab = context.tabs[i]!;
        scored.push({
          score: score + 0.6,
          row: {
            type: "tab",
            id: tab.id,
            kind: tab.kind,
            title: tab.title,
            ...(f.detail ? { detail: f.detail } : {}),
            ...(tab.icon ? { icon: tab.icon } : {}),
          },
        });
      }
    }
  }
  if (context.workspaces.length > 0) {
    const foldedWs = foldedTexts(context.workspaces, "omnibarWorkspaces", (list) =>
      list.map((workspace) => ({
        nameLower: workspace.name.toLowerCase(),
        detailLower: workspace.detail?.toLowerCase(),
      })),
    );
    for (let i = 0; i < context.workspaces.length; i += 1) {
      const f = foldedWs[i]!;
      const score = bestOfTwoFolded(needle, f.nameLower, f.detailLower);
      if (score > 0) {
        const workspace = context.workspaces[i]!;
        scored.push({
          score: score + 0.5,
          row: {
            type: "workspace",
            id: workspace.id,
            title: workspace.name,
            ...(workspace.detail ? { detail: workspace.detail } : {}),
          },
        });
      }
    }
  }
  if (context.sessions.length > 0) {
    const foldedSessions = foldedTexts(context.sessions, "omnibarSessions", (list) =>
      list.map((session) => ({
        titleLower: session.title.toLowerCase(),
        detailLower: session.detail?.toLowerCase(),
      })),
    );
    for (let i = 0; i < context.sessions.length; i += 1) {
      const f = foldedSessions[i]!;
      const score = bestOfTwoFolded(needle, f.titleLower, f.detailLower);
      if (score > 0) {
        const session = context.sessions[i]!;
        scored.push({
          score: score + 0.4,
          row: {
            type: "session",
            id: session.sessionId,
            title: session.title,
            ...(session.harness ? { harness: session.harness } : {}),
            ...(session.icon ? { sessionIcon: session.icon } : {}),
            ...(session.detail ? { detail: session.detail } : {}),
          },
        });
      }
    }
  }
  if (context.folders.length > 0) {
    const foldedFolders = foldedTexts(context.folders, "omnibarFolders", (list) =>
      list.map((path) => {
        const slash = path.lastIndexOf("/");
        const base = slash >= 0 ? path.slice(slash + 1) : path;
        return { pathLower: path.toLowerCase(), baseLower: base.toLowerCase() };
      }),
    );
    for (let i = 0; i < context.folders.length; i += 1) {
      const f = foldedFolders[i]!;
      const score = bestOfTwoFolded(needle, f.pathLower, f.baseLower);
      if (score > 0) scored.push({ score: score + 0.3, row: { type: "folder", path: context.folders[i]! } });
    }
  }
  if (context.commands.length > 0) {
    const foldedCommands = foldedTexts(context.commands, "omnibarCommands", (list) =>
      list.map((command) => command.toLowerCase()),
    );
    for (let i = 0; i < context.commands.length; i += 1) {
      const score = foldedScore(needle, foldedCommands[i]!);
      if (score > 0) scored.push({ score: score + cmdWeight, row: { type: "command", command: context.commands[i]! } });
    }
  }
  if (context.history.length > 0) {
    const foldedHistory = foldedTexts(context.history, "omnibarHistory", (list) =>
      list.map((entry) => ({
        titleLower: entry.title?.toLowerCase(),
        urlLower: stripUrlPrefix(entry.url).toLowerCase(),
      })),
    );
    for (let i = 0; i < context.history.length; i += 1) {
      const f = foldedHistory[i]!;
      const score = bestOfTwoFolded(needle, f.titleLower, f.urlLower);
      if (score > 0) {
        const entry = context.history[i]!;
        scored.push({
          score: score + histWeight,
          row: {
            type: "history",
            url: entry.url,
            ...(entry.title ? { title: entry.title } : {}),
            ...(entry.icon ? { icon: entry.icon } : {}),
          },
        });
      }
    }
  }

  if (scored.length > 1) scored.sort((a, b) => b.score - a.score);
  const out: OmnibarRow[] = [];
  if (kind === "terminal") out.push({ type: "run", text });
  else if (kind === "browser") out.push({ type: "open", text });
  const keep = Math.min(scored.length, MAX_ROWS - out.length - 1);
  for (let i = 0; i < keep; i += 1) out.push(scored[i]!.row);
  out.push({ type: "ask", text });
  return out;
}

/// The selection after Down/Ctrl-N (`step` 1) or Up/Ctrl-P (`step` -1) (Lucas 2026-10-26): Down
/// on the last row wraps to the first, and Up on the first row returns to the field (-1, no row:
/// Return sends the prompt), so the caret can move again. From the field Down takes the first row
/// and Up the last.
export function stepSelection(current: number, step: 1 | -1, count: number): number {
  if (count === 0) return -1;
  if (current < 0) return step === 1 ? 0 : count - 1;
  if (step === 1) return (current + 1) % count;
  return current - 1;
}

/// The row Enter takes before the arrows move: the typed text's own row. None for an
/// empty bar, where Enter makes the selected kind as it is (an empty terminal or chat).
export function defaultRow(rows: OmnibarRow[], kind: TabKind, query: string): number {
  if (!query.trim()) return -1;
  return kind === "agent" ? rows.length - 1 : 0;
}
