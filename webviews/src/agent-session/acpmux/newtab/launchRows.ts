// The omnibar's agent rows (Lawrence 2026-11-13: "omnibar needs to be able to create new agent
// chats, search through all existing workspaces/terminals/panes/etc, search through history, and
// also launch claude code/codex/opencode in certain directories"): "Start <agent> in <folder>",
// with the folder completed from the folders the page knows
// and, for a typed path, from the disk (`folder.complete`, answered later: ``FolderListing``).
// Pure and synchronous: a keystroke reads only the lists it is given, never the disk.
import { foldedScore, foldedTexts } from "../omnibar";
import { type AcpmuxSessionEntry, homePath, isInternalFolder } from "../sessionList";

/// An agent the page can start: its catalog id (`claude`, `codex`, `opencode`) and name.
export type LaunchAgent = { id: string; name: string };

/// The disk's subfolders of `parent` (absolute, no trailing slash but `/` itself), as the host's
/// `folder.complete` answered them: names only, folders only.
export type FolderListing = { parent: string; folders: readonly string[] };

/// What the text asks to start: which agents, and the folder text after them (`~/fun/cm`, `cmux`,
/// empty for "the folders you use").
export type LaunchIntent = {
  agents: LaunchAgent[];
  /// The folder as typed, without the agent word or `in`.
  path: string;
  /// The agent word as typed ("claude"), absent when the text is a path alone.
  word?: string;
  /// The text before the path as typed ("codex in "): Tab's fill keeps it.
  before?: string;
  /// The text named an agent by its whole name: its rows lead, above Ask, and Return takes them.
  named: boolean;
};

export const MAX_LAUNCH_ROWS = 4;
/// The shortest agent word that names an agent ("cod" is Codex; "co" and "c" are nothing).
const MIN_AGENT_WORD = 3;
/// The shortest folder name a word alone finds ("cm" asks, "cmux" finds ~/fun/cmux).
const MIN_FOLDER_WORD = 3;

const WHITESPACE_RE = /\s/;
const WHITESPACE_RUN_RE = /\s+/;
const IN_PREFIX_RE = /^in(?:\s+|$)/i;
const ROOT_OR_HOME_RE = /^\/(?:(?:Users|home)(?:\/[^/]+)?)?\/?$/;

function isAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 128) return false;
  }
  return true;
}

function foldLocale(text: string): string {
  return isAscii(text) ? text.toLowerCase() : text.toLocaleLowerCase();
}

/// Strip trailing slashes while preserving a single leading `/` (matches `text.replace(/(.)\/+$/, "$1")`).
function stripTrailingSlashesKeepRoot(text: string): string {
  let end = text.length;
  while (end > 1 && text.charCodeAt(end - 1) === 47 /* / */) end -= 1;
  return end === text.length ? text : text.slice(0, end);
}

/// Strip all trailing slashes (matches `text.replace(/\/+$/, "")`).
function stripAllTrailingSlashes(text: string): string {
  let end = text.length;
  while (end > 0 && text.charCodeAt(end - 1) === 47 /* / */) end -= 1;
  return end === text.length ? text : text.slice(0, end);
}

function firstWord(lowered: string): string {
  const space = lowered.search(WHITESPACE_RUN_RE);
  return space < 0 ? lowered : lowered.slice(0, space);
}

/// The agents the first word names: a prefix of the id or of the name's first word ("open" is
/// OpenCode, "cla" is Claude Code; "code" is Codex, never Claude Code's second word). `exact` when
/// the word is a whole id or first name word ("codex", "claude"): only then do its rows lead and
/// take Return, as Chrome's omnibox enters a keyword only on the whole keyword. A prefix still lists
/// them, in their section, so the top row does not change on every letter of "clarify".
type FoldedLaunchAgent = {
  agent: LaunchAgent;
  idLower: string;
  nameLower: string;
  nameFirst: string;
  hasSpace: boolean;
};

function getFoldedAgents(agents: readonly LaunchAgent[]): readonly FoldedLaunchAgent[] {
  return foldedTexts(agents, "launchAgents", (list) =>
    list.map((agent) => {
      const nameLower = foldLocale(agent.name);
      return {
        agent,
        idLower: foldLocale(agent.id),
        nameLower,
        nameFirst: firstWord(nameLower),
        hasSpace: nameLower.includes(" "),
      };
    }),
  );
}

function agentsNamed(word: string, agents: readonly LaunchAgent[]): { agents: LaunchAgent[]; exact: boolean } {
  const needle = foldLocale(word);
  if (needle.length < MIN_AGENT_WORD) return { agents: [], exact: false };
  const foldedAgents = getFoldedAgents(agents);
  const exact: LaunchAgent[] = [];
  const prefix: LaunchAgent[] = [];
  for (let i = 0; i < foldedAgents.length; i += 1) {
    const entry = foldedAgents[i]!;
    if (entry.idLower === needle || entry.nameFirst === needle) {
      exact.push(entry.agent);
    } else if (exact.length === 0 && (entry.idLower.startsWith(needle) || entry.nameFirst.startsWith(needle))) {
      prefix.push(entry.agent);
    }
  }
  if (exact.length > 0) return { agents: exact, exact: true };
  return { agents: prefix, exact: false };
}

/// A typed path: `~`, `~/…`, `/…`.
export function looksLikePath(text: string): boolean {
  return text === "~" || text.startsWith("~/") || text.startsWith("/");
}

/// `~/fun` to `/Users/me/fun` (with `home`); anything else as it is.
export function expandHome(path: string, home: string | undefined): string {
  if (!home) return path;
  if (path === "~") return home;
  return path.startsWith("~/") ? `${stripAllTrailingSlashes(home)}${path.slice(1)}` : path;
}

/// A folder as the person picked or typed it, as the path every start names: `~/…` under `home` (this Mac's, when
/// the page knows it), anything else as it is.
export function pickedFolderPath(cwd: string, home: string | undefined): string {
  return cwd.startsWith("~/") ? expandHome(cwd, home) : cwd;
}

/// What the text asks to start, or undefined for text that names no agent and no folder:
/// "claude ~/fun/cmux", "codex in cmux", "opencode" (the folders used lately), "~/fun/cmux"
/// (a path alone starts the default agent there). Two or more words where the second is not a
/// path or `in` are a prompt ("claude why is this slow"), never a launch.
export function launchIntent(
  text: string,
  agents: readonly LaunchAgent[],
  defaultAgent?: string,
): LaunchIntent | undefined {
  const query = text.trim();
  if (!query || !agents.length) return undefined;
  if (looksLikePath(query)) {
    if (WHITESPACE_RE.test(query)) return undefined;
    const first = agents.find((agent) => agent.id === defaultAgent);
    return {
      agents: first ? [first, ...agents.filter((agent) => agent !== first)] : [...agents],
      path: query,
      named: false,
    };
  }
  // A whole name of several words leads ("claude code ~/x"), else the first word ("claude ~/x").
  const folded = foldLocale(query);
  const foldedAgents = getFoldedAgents(agents);
  let whole: LaunchAgent | undefined;
  for (let i = 0; i < foldedAgents.length; i += 1) {
    const entry = foldedAgents[i]!;
    if (
      entry.hasSpace &&
      (folded === entry.nameLower ||
        (folded.startsWith(entry.nameLower) && folded.charCodeAt(entry.nameLower.length) === 32))
    ) {
      whole = entry.agent;
      break;
    }
  }
  const word = whole ? query.slice(0, whole.name.length) : firstWord(query);
  const found = whole ? { agents: [whole], exact: true } : agentsNamed(word, agents);
  const named = found.agents;
  if (!named.length) {
    // One word that may name a folder ("cmux"): the default agent there, below the matches.
    const first = agents.find((agent) => agent.id === defaultAgent);
    if (!first || WHITESPACE_RE.test(query) || query.length < MIN_FOLDER_WORD) return undefined;
    return { agents: [first], path: query, named: false };
  }
  const rest = query.slice(word.length).trim().replace(IN_PREFIX_RE, "");
  // The rest is a folder (a path or one word), else the text is a prompt to the agent.
  const restIsPath = looksLikePath(rest);
  if (rest && !restIsPath && (WHITESPACE_RE.test(rest) || rest.length < MIN_FOLDER_WORD)) return undefined;
  if (restIsPath && WHITESPACE_RE.test(rest)) return undefined;
  const before = rest && restIsPath ? query.slice(0, query.length - rest.length) : undefined;
  return { agents: named, path: rest, word, named: found.exact, ...(before ? { before } : {}) };
}

function folderBaseName(folder: string): string {
  const trimmed = stripAllTrailingSlashes(folder);
  const slash = trimmed.lastIndexOf("/");
  return slash < 0 ? trimmed : trimmed.slice(slash + 1);
}

/// The known folders a typed folder text finds, best first: for a path, the folders under it (the
/// path itself first when it is one); for a word, the folders whose name starts with it, then
/// those with a word of it; empty text, the known folders in their order (most recent first).
/// `listing` adds the disk's subfolders of the typed path's parent when it answers that parent.
export function folderMatches(
  path: string,
  known: readonly string[],
  options: { home?: string; listing?: FolderListing; limit?: number } = {},
): string[] {
  const limit = options.limit ?? MAX_LAUNCH_ROWS;
  const seen = new Set<string>();
  const out: { folder: string; score: number; index: number }[] = [];
  const add = (folder: string, score: number, index: number) => {
    const key = stripTrailingSlashesKeepRoot(folder);
    // A peer's scratch folder is never a start, whichever list named it (a host project, the disk).
    if (seen.has(key) || isInternalFolder(key)) return;
    seen.add(key);
    out.push({ folder: key, score, index });
  };
  if (!path) {
    const end = Math.min(limit, known.length);
    for (let index = 0; index < end; index += 1) add(known[index]!, 1, index);
    return out.map((entry) => entry.folder);
  }
  if (looksLikePath(path)) {
    const full = expandHome(path, options.home);
    const needle = foldLocale(full);
    const bare = stripTrailingSlashesKeepRoot(needle);
    // Cache lowercased known folder paths once per `known` list so path-mode keystrokes avoid
    // repeating `toLocaleLowerCase()` on every known folder.
    const foldedPaths = foldedTexts(known, "launchPaths", (list) => list.map((folder) => foldLocale(folder)));
    for (let index = 0; index < known.length; index += 1) {
      const hay = foldedPaths[index]!;
      if (hay === bare) add(known[index]!, 3, index);
      else if (hay.startsWith(needle)) add(known[index]!, 2, index);
    }
    const listing = options.listing;
    if (listing && listing.parent === parentOf(full)) {
      const name = foldLocale(full.slice(full.lastIndexOf("/") + 1));
      const base = listing.parent === "/" ? "" : listing.parent;
      const listingFolders = listing.folders;
      const foldedListing = foldedTexts(listingFolders, "listingLower", (list) => list.map(foldLocale));
      for (let index = 0; index < listingFolders.length; index += 1) {
        const childLower = foldedListing[index]!;
        if (!childLower.startsWith(name)) continue;
        add(`${base}/${listingFolders[index]!}`, childLower === name ? 3 : 1.5, known.length + index);
      }
    }
  } else {
    const needle = path.trim().toLowerCase();
    // Each folder's name and `~` path lowercased once per list, not on every key (foldedTexts).
    const folded = foldedTexts(known, "folders", (list) =>
      list.map((folder) => ({
        name: folderBaseName(folder).toLowerCase(),
        shown: homePath(folder).toLowerCase(),
      })),
    );
    const allowShown = needle.length >= MIN_FOLDER_WORD;
    for (let index = 0; index < known.length; index += 1) {
      const texts = folded[index]!;
      const score = foldedScore(needle, texts.name);
      if (score >= 2) add(known[index]!, score, index);
      else if (allowShown && foldedScore(needle, texts.shown) >= 2) add(known[index]!, 1, index);
    }
  }
  if (out.length > 1) out.sort((a, b) => b.score - a.score || a.index - b.index);
  const take = Math.min(limit, out.length);
  const result: string[] = [];
  for (let i = 0; i < take; i += 1) result.push(out[i]!.folder);
  return result;
}

/// The folder whose subfolders complete `full`'s last part: `/Users/me/fun` for
/// `/Users/me/fun/cm`, the folder itself for `/Users/me/fun/`. Undefined for a relative path.
export function parentOf(full: string): string | undefined {
  if (!full.startsWith("/")) return undefined;
  const at = full.lastIndexOf("/");
  return at <= 0 ? "/" : full.slice(0, at);
}

/// The folder `folder.complete` is asked about for the typed text, or undefined when the text is
/// no launch of a typed path (a word, a prompt, an address).
export function listingWanted(
  text: string,
  agents: readonly LaunchAgent[],
  home: string | undefined,
  defaultAgent?: string,
): string | undefined {
  const intent = launchIntent(text, agents, defaultAgent);
  if (!intent || !looksLikePath(intent.path)) return undefined;
  // "/model" or "/rev" is a slash command being typed, not a folder under /: only "/" itself or a
  // path with a second part ("/Users/") lists from the disk.
  if (intent.path.startsWith("/") && intent.path !== "/" && intent.path.indexOf("/", 1) < 0) return undefined;
  const full = expandHome(intent.path, home);
  return full.startsWith("/") ? parentOf(full) : undefined;
}

/// One "Start <agent> in <folder>" row; `fill` is the field's text with the folder completed and a
/// slash after it (→, End or Tab take it, the way a shell completes a folder).
export type LaunchRow = { type: "launch"; harness: string; agent: string; folder: string; fill?: string };

/// The launch rows for the text: each named agent in each matching folder (the first agent first),
/// or for a path alone the default agent there and, in its best folder, the other agents too.
export function launchRows(
  text: string,
  context: {
    agents: readonly LaunchAgent[];
    folders: readonly string[];
    defaultAgent?: string;
    home?: string;
    listing?: FolderListing;
  },
): { rows: LaunchRow[]; named: boolean } {
  const intent = launchIntent(text, context.agents, context.defaultAgent);
  if (!intent) return { rows: [], named: false };
  const folders = folderMatches(intent.path, context.folders, {
    ...(context.home ? { home: context.home } : {}),
    ...(context.listing ? { listing: context.listing } : {}),
  });
  if (!folders.length) return { rows: [], named: false };
  const pathIsLikePath = Boolean(intent.path) && looksLikePath(intent.path);
  const pathStartsTilde = pathIsLikePath && intent.path.startsWith("~");
  const prefix = intent.before ?? "";
  const makeRow = (agent: LaunchAgent, folder: string): LaunchRow => {
    if (!pathIsLikePath) {
      return { type: "launch", harness: agent.id, agent: agent.name, folder };
    }
    const shown = pathStartsTilde ? homePath(folder) : folder;
    return { type: "launch", harness: agent.id, agent: agent.name, folder, fill: `${prefix}${shown}/` };
  };
  const rows: LaunchRow[] = [];
  if (intent.named) {
    outer: for (let f = 0; f < folders.length; f += 1) {
      const folder = folders[f]!;
      for (let a = 0; a < intent.agents.length; a += 1) {
        rows.push(makeRow(intent.agents[a]!, folder));
        if (rows.length === MAX_LAUNCH_ROWS) break outer;
      }
    }
  } else {
    const lead = intent.agents[0];
    const best = folders[0];
    if (lead && best) rows.push(makeRow(lead, best));
    for (let a = 1; a < intent.agents.length && rows.length < MAX_LAUNCH_ROWS; a += 1) {
      rows.push(makeRow(intent.agents[a]!, best!));
    }
    if (lead) {
      for (let f = 1; f < folders.length && rows.length < MAX_LAUNCH_ROWS; f += 1) {
        rows.push(makeRow(lead, folders[f]!));
      }
    }
  }
  // A word after the agent's name leads only when it is a folder's whole name ("codex cmux"): a
  // word that only starts one ("claude tests" with ~/code/tests-e2e) may be a one-word prompt, so
  // its starts list under Ask and Return still asks.
  const word = intent.path && !pathIsLikePath ? foldLocale(intent.path) : undefined;
  let whole = !word;
  if (word) {
    for (let i = 0; i < folders.length; i += 1) {
      const folder = folders[i]!;
      const slash = folder.lastIndexOf("/");
      const tail = slash < 0 ? folder : folder.slice(slash + 1);
      if (foldLocale(tail) === word) {
        whole = true;
        break;
      }
    }
  }
  return { rows, named: intent.named && whole };
}

/// The most folders the field searches: the projects, then the newest chats' folders.
export const MAX_KNOWN_FOLDERS = 200;

/// `/`, `/Users`, a home folder, a private agent-home folder, a peer's scratch folder: never a
/// folder to start in.
function startable(cwd: string | undefined): cwd is string {
  return !!cwd && cwd.startsWith("/") && !ROOT_OR_HOME_RE.test(cwd) && !isInternalFolder(cwd);
}

/// The folder the field completes from for a chat: its own folder when it works on this Mac and may start one.
export function omnibarFolder(session: AcpmuxSessionEntry): string | undefined {
  if (session.peer || session.hostKind === "cloud" || !startable(session.cwd)) return undefined;
  return stripTrailingSlashesKeepRoot(session.cwd);
}

/// The folders the field completes from: this Mac's projects in the host's order, then the
/// folders of the newest chats here (`recent`, newest first: sessionList.ts `recentFolders` of
/// `omnibarFolder`), once each.
export function omnibarFolders(
  projects: readonly { cwd: string; peer?: string }[] | undefined,
  recent: readonly string[],
): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  const add = (cwd: string | undefined) => {
    if (!startable(cwd) || out.length >= MAX_KNOWN_FOLDERS) return;
    const key = stripTrailingSlashesKeepRoot(cwd);
    if (seen.has(key)) return;
    seen.add(key);
    out.push(key);
  };
  if (projects) {
    for (let i = 0; i < projects.length && out.length < MAX_KNOWN_FOLDERS; i += 1) {
      const project = projects[i]!;
      if (!project.peer) add(project.cwd);
    }
  }
  for (let i = 0; i < recent.length && out.length < MAX_KNOWN_FOLDERS; i += 1) {
    add(recent[i]);
  }
  return out;
}
