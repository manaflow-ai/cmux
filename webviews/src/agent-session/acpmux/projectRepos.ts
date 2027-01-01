// Folders grouped by their repository for the project pickers (Austin and Leo 2026-10-20: the
// folder popover listed every worktree of cmux as a project of its own, "agent-caller-scoped-…",
// "issue-22273-…", each with a letter tile). A worktree is a branch of one project, not a project:
// the popover draws one row per repository and its other worktrees one level under it.
//
// The host reads each folder's repository from its `.git` (`project.list` answers `repos`,
// AgentPaneProjectRepo.swift: the main checkout's folder, the name, the branch, the GitHub
// repository). Without it (an older host, a gallery state) the usual worktree homes stand in:
// `~/.cmux/worktrees/<repo>/<lane>`, `<repo>/.worktrees/<lane>`, `<repo>/.claude/worktrees/<lane>`,
// Conductor's `workspaces/<repo>/<lane>`, Codex's `.codex/worktrees/<id>/<repo>` and a lane's
// `wt/lanes/<lane>/<repo>`.

import { githubRepository } from "./githubRepository";

/// A folder's repository, as the host read it.
export type ProjectRepo = {
  /// The main checkout's folder; every worktree of one repository has the same.
  root: string;
  /// The checkout (main or worktree) holding the folder: a folder inside it is named by its path below.
  top?: string;
  name: string;
  /// The folder's branch; none while detached.
  branch?: string;
  /// `owner/name` of its GitHub `origin`.
  github?: string;
};

/// The `repos` of a `project.list` answer, each checked: anything malformed is left out.
export function parseProjectRepos(value: unknown): Record<string, ProjectRepo> {
  const repos: Record<string, ProjectRepo> = {};
  if (!value || typeof value !== "object" || Array.isArray(value)) return repos;
  for (const [cwd, entry] of Object.entries(value as Record<string, unknown>)) {
    if (!entry || typeof entry !== "object") continue;
    const { root, top, name, branch, github } = entry as Record<string, unknown>;
    if (typeof root !== "string" || !root.startsWith("/") || typeof name !== "string" || !name) continue;
    const repository = githubRepository(github);
    repos[cwd] = {
      root,
      ...(typeof top === "string" && top.startsWith("/") ? { top } : {}),
      name,
      ...(typeof branch === "string" && branch ? { branch } : {}),
      ...(repository ? { github: repository } : {}),
    };
  }
  return repos;
}

function trim(path: string): string {
  let end = path.length;
  while (end > 1 && path.charCodeAt(end - 1) === 47) end -= 1;
  return end === path.length ? path : path.slice(0, end);
}

function baseName(path: string): string {
  const trimmed = trim(path);
  const slash = trimmed.lastIndexOf("/");
  return slash >= 0 ? trimmed.slice(slash + 1) : trimmed;
}

const GUESS_CMUX_RE = /\/\.cmux\/worktrees(?:\.noindex)?\/([^/]+)\/([^/]+)$/;
const GUESS_CONDUCTOR_RE = /\/conductor\/workspaces\/([^/]+)\/([^/]+)$/;
const GUESS_CODEX_RE = /\/\.codex\/worktrees\/[^/]+\/([^/]+)$/;
const GUESS_DOT_WT_RE = /\/([^/]+)\/(?:\.worktrees|\.claude\/worktrees)\/([^/]+)$/;
const GUESS_CHECKOUTS_RE = /\/checkouts\/([^/]+)\/([^/]+)$/;
const GUESS_DASH_WT_RE = /\/([^/]+)-worktrees\/([^/]+)$/;
const GUESS_WT_LANES_RE = /\/wt\/lanes\/([^/]+)\/([^/]+)$/;
const HOME_FOLDER_RE = /^\/(?:Users|home)\/[^/]+$/;
const SCRATCH_FOLDER_RE =
  /\/[^/]+\.noindex(?:\/|$)|\/\.wt-mirrors\/|\/\.cache\/|^\/(?:private\/)?tmp\/|^\/(?:private\/)?var\/folders\//;
const QUERY_WS_RE = /\s+/;

function makeGuessed(name: string, branch?: string): ProjectRepo {
  return { root: GUESSED + name.toLowerCase(), name, ...(branch ? { branch } : {}) };
}

/// The repository a worktree's path names, for a folder the host said nothing about. `root` is a
/// stand-in key (the repository's folder is not known), shared by every worktree of that name.
export function guessProjectRepo(cwd: string): ProjectRepo | undefined {
  const path = trim(cwd);
  const hasWorktrees = path.includes("worktrees");
  if (hasWorktrees && path.includes("/.cmux/worktrees")) {
    const m = GUESS_CMUX_RE.exec(path);
    if (m) return makeGuessed(m[1]!, m[2]!);
  }
  if (path.includes("/conductor/workspaces/")) {
    const m = GUESS_CONDUCTOR_RE.exec(path);
    if (m) return makeGuessed(m[1]!, m[2]!);
  }
  if (hasWorktrees) {
    if (path.includes("/.codex/worktrees/")) {
      const m = GUESS_CODEX_RE.exec(path);
      if (m) return makeGuessed(m[1]!);
    }
    if (path.includes("/.worktrees/") || path.includes("/.claude/worktrees/")) {
      const m = GUESS_DOT_WT_RE.exec(path);
      if (m) return makeGuessed(m[1]!, m[2]!);
    }
  }
  if (path.includes("/checkouts/")) {
    const m = GUESS_CHECKOUTS_RE.exec(path);
    if (m) return makeGuessed(m[1]!, m[2]!.replaceAll("--", "/"));
  }
  if (hasWorktrees && path.includes("-worktrees/")) {
    const m = GUESS_DASH_WT_RE.exec(path);
    if (m) return makeGuessed(m[1]!, m[2]!);
  }
  if (path.includes("/wt/lanes/")) {
    const m = GUESS_WT_LANES_RE.exec(path);
    if (m) return makeGuessed(m[2]!, m[1]!);
  }
  return undefined;
}

/// A guessed repository's key: never a path.
const GUESSED = "\u0000repo:";

/// A folder the pickers offer: its path (`id`), name and, when known, its repository.
export type RepoFolder = { id: string; label: string; repo?: ProjectRepo };

/// One repository's folders, in the order given (newest first). `lead` is what its row picks.
export type RepoGroup<T extends RepoFolder> = {
  key: string;
  name: string;
  github?: string;
  lead: T;
  /// Every folder of the repository, `lead` included, newest first.
  members: T[];
};

/// The folder's repository: the host's, else a guess from its path.
export function folderRepo(folder: RepoFolder): ProjectRepo | undefined {
  return folder.repo ?? guessProjectRepo(folder.id);
}

/// The home folder itself (`/Users/me`, `/home/me`): where a shell starts, not a project.
export function isHomeFolder(path: string): boolean {
  return HOME_FOLDER_RE.test(trim(path));
}

/// A lane's or agent's scratch folder: Spotlight-hidden `.noindex` checkouts, caches, temp folders
/// and the lane mirrors (`.wt-mirrors/<owner>/<repo>.git`). Never a project row of its own; it shows
/// only folded under a repository it is known to belong to. Judged by where it lives, never by its
/// name alone: `~/leo--feature` is an ordinary folder, and a lane checkout under `checkouts/<repo>/`
/// is placed under its repository by `guessProjectRepo`.
export function isScratchFolder(path: string): boolean {
  return SCRATCH_FOLDER_RE.test(trim(path));
}

/// One repository however many clones hold it: its GitHub `owner/name`, else its main checkout.
const repoKey = (repo: ProjectRepo) => (repo.github ? "\u0000github:" + repo.github.toLowerCase() : repo.root);

/// The folders grouped by repository, each group where its newest folder was (Leo 2026-10-21: the
/// New Tab picker listed cmux twice, as "cmux · ~/Projects" with 19 branches and with 63, then
/// each lane's checkout as a project). Every clone and worktree of one GitHub repository is one row.
/// A folder the host said nothing about joins the repository whose checkout holds it, else the one
/// its worktree path names (`~/.cmux/worktrees/cmux/x`, `checkouts/cmux/x`: the host's repository
/// of that name when there is one), else a guessed one whose name is its own as the main checkout
/// (`~/Projects/cmux`), else it is a row of its own. A lane's scratch folder in no repository, and
/// the home folder, are left out unless current. The members carry their repository as resolved.
export function groupByRepo<T extends RepoFolder>(
  folders: readonly T[],
  current?: string,
  leadPreference: "current" | "main" = "current",
): RepoGroup<T>[] {
  // Each name's repository, or null when two repositories share it: a guess can't tell which.
  const byName = new Map<string, ProjectRepo | null>();
  // The checkouts the host named: a worktree's own top with its branch, and its main checkout.
  const checkouts = new Map<string, ProjectRepo>();
  for (let i = 0; i < folders.length; i += 1) {
    const repo = folders[i]!.repo;
    if (!repo) continue;
    const name = repo.name.toLowerCase();
    const seen = byName.get(name);
    byName.set(name, seen === undefined || (seen && repoKey(seen) === repoKey(repo)) ? repo : null);
    const top = trim(repo.top ?? repo.root);
    if (!checkouts.has(top)) checkouts.set(top, repo);
    const root = trim(repo.root);
    if (!checkouts.has(root)) {
      const { branch: _branch, ...main } = repo;
      checkouts.set(root, { ...main, top: repo.root });
    }
  }
  const hasCheckouts = checkouts.size > 0;
  const resolved: T[] = [];
  let guessed: Set<string> | undefined;
  for (let i = 0; i < folders.length; i += 1) {
    const folder = folders[i]!;
    let repo = folder.repo;
    if (!repo) {
      if (hasCheckouts) {
        for (let path = trim(folder.id); path;) {
          const hit = checkouts.get(path);
          if (hit) {
            repo = hit;
            break;
          }
          const cut = path.lastIndexOf("/");
          if (cut <= 0) break;
          path = path.slice(0, cut);
        }
      }
      if (!repo) {
        const guess = guessProjectRepo(folder.id);
        if (guess) {
          const named = byName.get(guess.name.toLowerCase());
          if (named) {
            const { top: _top, branch: _branch, ...baseRepo } = named;
            repo = { ...baseRepo, ...(guess.branch ? { branch: guess.branch } : {}) };
          } else {
            repo = guess;
          }
        }
      }
    }
    if (folder.id !== current && (isHomeFolder(folder.id) || (!repo && isScratchFolder(folder.id)))) continue;
    const entry = repo && repo !== folder.repo ? { ...folder, repo } : folder;
    resolved.push(entry);
    if (entry.repo?.root.startsWith(GUESSED)) {
      guessed ??= new Set();
      guessed.add(entry.repo.root);
    }
  }
  const groups = new Map<string, T[]>();
  for (let i = 0; i < resolved.length; i += 1) {
    const folder = resolved[i]!;
    let key: string;
    if (folder.repo) {
      key = repoKey(folder.repo);
    } else if (guessed) {
      const candidate = GUESSED + folder.label.toLowerCase();
      key = guessed.has(candidate) ? candidate : folder.id;
    } else {
      key = folder.id;
    }
    const members = groups.get(key);
    if (members) members.push(folder);
    else groups.set(key, [folder]);
  }
  const out: RepoGroup<T>[] = [];
  for (const [key, members] of groups) {
    let repo: ProjectRepo | undefined;
    let selected: T | undefined;
    let firstMain: T | undefined;
    let firstNoRepo: T | undefined;
    for (let i = 0; i < members.length; i += 1) {
      const member = members[i]!;
      if (!repo && member.repo) repo = member.repo;
      if (!selected && member.id === current) selected = member;
      if (!firstMain && isMainCheckout(member)) firstMain = member;
      if (!firstNoRepo && !member.repo) firstNoRepo = member;
    }
    let selectedRootMain: T | undefined;
    const selectedRoot = selected?.repo?.root;
    if (selectedRoot) {
      for (let i = 0; i < members.length; i += 1) {
        const member = members[i]!;
        if (member.id === selectedRoot && isMainCheckout(member)) {
          selectedRootMain = member;
          break;
        }
      }
    }
    const lead =
      (leadPreference === "current" ? selected : undefined) ??
      selectedRootMain ??
      firstMain ??
      firstNoRepo ??
      selected ??
      members[0]!;
    out.push({
      key,
      name: repo?.name ?? lead.label,
      ...(repo?.github ? { github: repo.github } : {}),
      lead,
      members,
    });
  }
  return out;
}

/// One project per repository for a picker that lists no worktrees (the New Tab hero and
/// environment card): each group's lead, so lane checkouts and scratch folders never fill it.
export function projectRows<T extends { cwd: string; label: string; repo?: ProjectRepo }>(
  projects: readonly T[],
  current?: string,
): T[] {
  const folders: { id: string; label: string; repo?: ProjectRepo; project: T }[] = [];
  for (let i = 0; i < projects.length; i += 1) {
    const project = projects[i]!;
    folders.push(
      project.repo
        ? { id: project.cwd, label: project.label, repo: project.repo, project }
        : { id: project.cwd, label: project.label, project },
    );
  }
  const groups = groupByRepo(folders, current);
  const out: T[] = [];
  for (let i = 0; i < groups.length; i += 1) out.push(groups[i]!.lead.project);
  return out;
}

/// The rows of a project menu that lists no worktrees (ProjectChooser: the new chat's hero, the New
/// Tab headline). With no words, one per repository, its lead (as projectRows): a lane's worktree,
/// a scratch folder and the home folder are no rows of their own (Leo, "why is this all misaligned
/// in the agent chat project selectin": two lane worktrees of cmux listed as two "cmux" projects).
/// With words, every folder whose name, path or machine has them all, but a repository's other
/// folders only when the words name them, not just their repository (shownRepoRows): "cmux" lists
/// cmux once, "next-reds" its lane, so a hidden folder is one search away. Another machine's
/// folders are never folded (this Mac reads none of their repositories) and come last, as given.
const REPO_QUERY_WS_RE = /\s+/;
const EMPTY_QUERY_WORDS: readonly string[] = [];

function queryWords(query: string): readonly string[] {
  const trimmed = query.trim();
  return trimmed ? trimmed.toLowerCase().split(REPO_QUERY_WS_RE) : EMPTY_QUERY_WORDS;
}

export function chooserRows<T extends ChooserProject>(projects: readonly T[], query: string, current?: string): T[] {
  const words = queryWords(query);
  const { local, remote, groups, ungrouped } = chooserBase(projects, current);
  if (words.length === 0) {
    const out: T[] = [];
    for (let i = 0; i < groups.length; i += 1) out.push(groups[i]!.lead.project);
    for (let i = 0; i < remote.length; i += 1) out.push(remote[i]!);
    return out;
  }
  const has = (project: T) => {
    const text = chooserText(project);
    return words.every((word) => text.includes(word));
  };
  const rows: T[] = [];
  for (const { group, worktrees } of shownRepoRows(groups, query, NO_KEYS)) {
    if (has(group.lead.project)) rows.push(group.lead.project);
    for (const worktree of worktrees) rows.push(worktree.project);
  }
  // A folder no repository's row stands for (the home folder, a scratch folder): by its own words.
  for (const project of local) if (ungrouped.has(project) && has(project)) rows.push(project);
  for (const project of remote) if (has(project)) rows.push(project);
  return rows;
}

type ChooserProject = { cwd: string; label: string; repo?: ProjectRepo; peer?: string; host?: string };
type ChooserFolder<T> = { id: string; label: string; repo?: ProjectRepo; project: T };
type ChooserBase<T> = { local: T[]; remote: T[]; groups: RepoGroup<ChooserFolder<T>>[]; ungrouped: Set<T> };
const NO_KEYS: ReadonlySet<string> = new Set();

/// What a search of the chooser does not depend on, kept per projects list (its last `current`): the split by machine
/// and the grouping by repository. Each typed letter regrouped every folder: at 1,100 projects 1.0 ms of the 1.2-1.8 ms
/// a letter cost, at 11,000 12 of 14-27 ms (test/project-chooser-search.test.ts). Keyed on the list, so a list
/// nothing holds any more is collected with its entry.
const chooserBases = new WeakMap<readonly object[], { current: string | undefined; base: ChooserBase<object> }>();
function chooserBase<T extends ChooserProject>(projects: readonly T[], current: string | undefined): ChooserBase<T> {
  const kept = chooserBases.get(projects);
  if (kept && kept.current === current) return kept.base as ChooserBase<T>;
  const local: T[] = [];
  const remote: T[] = [];
  const folders: ChooserFolder<T>[] = [];
  for (let i = 0; i < projects.length; i += 1) {
    const project = projects[i]!;
    if (project.peer) {
      remote.push(project);
    } else {
      local.push(project);
      folders.push({
        id: project.cwd,
        label: project.label,
        ...(project.repo ? { repo: project.repo } : {}),
        project,
      });
    }
  }
  const groups = groupByRepo(folders, current);
  const grouped = new Set<T>();
  for (let i = 0; i < groups.length; i += 1) {
    const members = groups[i]!.members;
    for (let j = 0; j < members.length; j += 1) grouped.add(members[j]!.project);
  }
  const ungrouped = new Set<T>();
  for (let i = 0; i < local.length; i += 1) {
    const project = local[i]!;
    if (!grouped.has(project)) ungrouped.add(project);
  }
  const base: ChooserBase<T> = { local, remote, groups, ungrouped };
  chooserBases.set(projects, { current, base: base as ChooserBase<object> });
  return base;
}

/// A project's words for the chooser's search, lowercased once per project object, not once per letter typed.
const chooserTexts = new WeakMap<object, string>();
function chooserText(project: ChooserProject): string {
  let text = chooserTexts.get(project);
  if (text === undefined) {
    text = `${project.label} ${project.cwd} ${project.host ?? ""}`.toLowerCase();
    chooserTexts.set(project, text);
  }
  return text;
}

/// The chooser's rows as it read them before chooserBase and chooserText kept anything: every folder regrouped and
/// lowercased again per call. The oracle of test/project-chooser-search.test.ts.
export function chooserRowsScan<
  T extends { cwd: string; label: string; repo?: ProjectRepo; peer?: string; host?: string },
>(projects: readonly T[], query: string, current?: string): T[] {
  const words = queryWords(query);
  const has = (project: T) => {
    const text = `${project.label} ${project.cwd} ${project.host ?? ""}`.toLowerCase();
    return words.every((word) => text.includes(word));
  };
  const local: T[] = [];
  const remote: T[] = [];
  const folders: { id: string; label: string; repo?: ProjectRepo; project: T }[] = [];
  for (let i = 0; i < projects.length; i += 1) {
    const project = projects[i]!;
    if (project.peer) {
      remote.push(project);
    } else {
      local.push(project);
      folders.push({
        id: project.cwd,
        label: project.label,
        ...(project.repo ? { repo: project.repo } : {}),
        project,
      });
    }
  }
  const groups = groupByRepo(folders, current);
  if (words.length === 0) {
    const out: T[] = [];
    for (let i = 0; i < groups.length; i += 1) out.push(groups[i]!.lead.project);
    for (let i = 0; i < remote.length; i += 1) out.push(remote[i]!);
    return out;
  }
  const rows: T[] = [];
  const shown = shownRepoRowsScan(groups, query, NO_KEYS);
  for (let i = 0; i < shown.length; i += 1) {
    const { group, worktrees } = shown[i]!;
    if (has(group.lead.project)) rows.push(group.lead.project);
    for (let j = 0; j < worktrees.length; j += 1) rows.push(worktrees[j]!.project);
  }
  // A folder no repository's row stands for (the home folder, a scratch folder): by its own words.
  const grouped = new Set<T>();
  for (let i = 0; i < groups.length; i += 1) {
    const members = groups[i]!.members;
    for (let j = 0; j < members.length; j += 1) grouped.add(members[j]!.project);
  }
  for (let i = 0; i < local.length; i += 1) {
    const project = local[i]!;
    if (!grouped.has(project) && has(project)) rows.push(project);
  }
  for (let i = 0; i < remote.length; i += 1) {
    const project = remote[i]!;
    if (has(project)) rows.push(project);
  }
  return rows;
}

/// `rows` in the places an opening first showed them (`placed`, their `cwd`s, which this updates): a row the
/// opening already showed keeps its place, and a new one goes after them. Leo, 2026-11-27: "when you open a new
/// tab the shown projects switch weird the placements get weird": the New Tab project card ordered its rows by
/// chat recency, so a chat working, the host's project answer or a late repository read moved them while the
/// page was in view (cmux-agent-pane-policy new_tab_projects.rs: positions belong to an opening).
export function keepPlaces<T extends { cwd: string }>(rows: readonly T[], placed: string[]): T[] {
  const places = withPlaces(rows, placed);
  placed.splice(0, placed.length, ...places);
  return inPlaces(rows, places);
}

/// `placed` with each row it does not hold yet after it, in the rows' order; `placed` itself when it holds
/// them all, so a component that keeps it in state sets it only when a row is new (no ref read in render,
/// which the React Compiler skips a component for: scripts/check-compiler-bails.mjs).
export function withPlaces(rows: readonly { cwd: string }[], placed: readonly string[]): readonly string[] {
  if (rows.length === 0) return placed;
  const have = new Set(placed);
  let added: string[] | undefined;
  for (let i = 0; i < rows.length; i += 1) {
    const cwd = rows[i]!.cwd;
    if (!have.has(cwd)) {
      have.add(cwd);
      (added ??= []).push(cwd);
    }
  }
  return added ? [...placed, ...added] : placed;
}

/// `rows` sorted by their place in `places` (each row's `cwd` is in it: withPlaces).
export function inPlaces<T extends { cwd: string }>(rows: readonly T[], places: readonly string[]): T[] {
  const place = new Map<string, number>();
  for (let i = 0; i < places.length; i += 1) place.set(places[i]!, i);
  return [...rows].sort((a, b) => place.get(a.cwd)! - place.get(b.cwd)!);
}

/// The projects in the order they were last used: those a chat used, newest chat first, then the
/// rest in the order given.
export function byRecentUse<T extends { cwd: string }>(projects: readonly T[], recent: readonly string[]): T[] {
  if (projects.length <= 1 || recent.length === 0) return projects.slice();
  const rank = new Map<string, number>();
  for (let i = 0; i < recent.length; i += 1) rank.set(trim(recent[i]!), i);
  // Each project's rank read once, not in every comparison: thousands of folders at Leo's scale,
  // sorted again whenever another folder's chat becomes the newest (bench/session-scale-typing.bench.ts).
  const decorated: { project: T; index: number; order: number }[] = [];
  for (let i = 0; i < projects.length; i += 1) {
    const project = projects[i]!;
    decorated.push({ project, index: i, order: rank.get(trim(project.cwd)) ?? recent.length });
  }
  decorated.sort((a, b) => a.order - b.order || a.index - b.index);
  const out: T[] = [];
  for (let i = 0; i < decorated.length; i += 1) out.push(decorated[i]!.project);
  return out;
}

/// What a worktree row is called: its branch, else its folder's name. A folder inside a checkout
/// is named by its path below it (`webviews/src`, `issue-22273/web`), so it never reads as the
/// checkout itself.
export function worktreeName(folder: RepoFolder): string {
  const repo = folderRepo(folder);
  const checkout = repo?.branch ?? baseName(repo?.top ?? folder.id);
  const below = belowCheckout(folder);
  if (!below) return checkout;
  return trim(repo!.top!) === trim(repo!.root) ? below : `${checkout}/${below}`;
}

/// The folder's path below its checkout's top (`webviews/src`), or nothing at the top itself.
export function belowCheckout(folder: RepoFolder): string | undefined {
  const top = folderRepo(folder)?.top;
  const id = trim(folder.id);
  if (!top || !id.startsWith(trim(top) + "/")) return undefined;
  return id.slice(trim(top).length + 1);
}

/// Whether the folder is its repository's main checkout itself, which needs no second name.
export function isMainCheckout(folder: RepoFolder): boolean {
  const repo = folderRepo(folder);
  return repo !== undefined && trim(folder.id) === trim(repo.root);
}

/// The rows a search shows: each group with any folder that matches every word, by the
/// repository's name, its GitHub name, a folder's name, branch or path. A folder other than the
/// lead gets a row of its own only when the words name it, not just its repository (typing "cmux"
/// lists cmux once, not each of its fifty worktrees). With no words, the `expanded` groups list
/// all their worktrees.
type ShownRepoQueryEntry = {
  lower: string;
  words: string[];
  rows: { group: RepoGroup<RepoFolder>; worktrees: RepoFolder[] }[];
};
const SHOWN_REPO_HISTORY = 8;
const shownRepoQueryCache = new WeakMap<readonly RepoGroup<RepoFolder>[], Map<string, ShownRepoQueryEntry>>();

function wordsNarrow(prevWords: readonly string[], nextWords: readonly string[]): boolean {
  for (let p = 0; p < prevWords.length; p += 1) {
    const prev = prevWords[p]!;
    let covered = false;
    for (let n = 0; n < nextWords.length; n += 1) {
      if (nextWords[n]!.includes(prev)) {
        covered = true;
        break;
      }
    }
    if (!covered) return false;
  }
  return true;
}

export function shownRepoRows<T extends RepoFolder>(
  groups: readonly RepoGroup<T>[],
  query: string,
  expanded: ReadonlySet<string>,
): { group: RepoGroup<T>; worktrees: T[] }[] {
  const trimmed = query.trim();
  if (!trimmed) {
    const out: { group: RepoGroup<T>; worktrees: T[] }[] = [];
    const hasExpanded = expanded.size > 0;
    for (let i = 0; i < groups.length; i += 1) {
      const group = groups[i]!;
      if (!hasExpanded || !expanded.has(group.key)) {
        out.push({ group, worktrees: [] });
      } else {
        const worktrees: T[] = [];
        for (let m = 0; m < group.members.length; m += 1) {
          const member = group.members[m]!;
          if (member !== group.lead) worktrees.push(member);
        }
        out.push({ group, worktrees });
      }
    }
    return out;
  }
  const lower = trimmed.toLowerCase();
  let history = shownRepoQueryCache.get(groups);
  let words: string[] | undefined;
  let narrowed: ShownRepoQueryEntry | undefined;
  if (history) {
    const exact = history.get(lower);
    if (exact) {
      history.delete(lower);
      history.set(lower, exact);
      return exact.rows as { group: RepoGroup<T>; worktrees: T[] }[];
    }
    words = lower.split(QUERY_WS_RE);
    for (const entry of history.values()) {
      if ((!narrowed || entry.rows.length < narrowed.rows.length) && wordsNarrow(entry.words, words)) {
        narrowed = entry;
      }
    }
  } else {
    words = lower.split(QUERY_WS_RE);
  }
  const rows: { group: RepoGroup<T>; worktrees: T[] }[] = [];
  const unshared: string[] = [];
  const sourceLen = narrowed ? narrowed.rows.length : groups.length;
  for (let g = 0; g < sourceLen; g += 1) {
    const group = (narrowed ? narrowed.rows[g]!.group : groups[g]!) as RepoGroup<T>;
    const { shared, own, worktree } = groupTexts(group);
    const members = group.members;
    unshared.length = 0;
    for (let w = 0; w < words.length; w += 1) {
      const word = words[w]!;
      if (!shared.includes(word)) unshared.push(word);
    }
    if (unshared.length === 0) {
      // Every word matched the repository's shared name: group matches, no worktree is named beyond it.
      if (members.length > 0) rows.push({ group, worktrees: [] });
      continue;
    }
    let any = false;
    const worktrees: T[] = [];
    for (let index = 0; index < members.length; index += 1) {
      const ownText = own[index]!;
      let matched = true;
      for (let w = 0; w < unshared.length; w += 1) {
        if (!ownText.includes(unshared[w]!)) {
          matched = false;
          break;
        }
      }
      if (!matched) continue;
      any = true;
      const member = members[index]!;
      if (member === group.lead) continue;
      const wtText = worktree(index);
      for (let w = 0; w < unshared.length; w += 1) {
        if (wtText.includes(unshared[w]!)) {
          worktrees.push(member);
          break;
        }
      }
    }
    if (any) rows.push({ group, worktrees });
  }
  if (!history) {
    history = new Map<string, ShownRepoQueryEntry>();
    shownRepoQueryCache.set(groups, history);
  }
  history.delete(lower);
  history.set(lower, { lower, words, rows });
  while (history.size > SHOWN_REPO_HISTORY) {
    const oldest = history.keys().next().value;
    if (oldest === undefined) break;
    history.delete(oldest);
  }
  return rows;
}

/// A group's lowercased search words, kept per group object: the repository's (`shared`), each member's own by its
/// index (`own`), and each member's worktree words, read only for a member that matches. Each typed letter
/// lowercased every member's label, name and path again, twice for a match.
type GroupTexts = { shared: string; own: string[]; worktree: (index: number) => string };
const groupTextsKept = new WeakMap<RepoGroup<RepoFolder>, GroupTexts>();
function groupTexts(group: RepoGroup<RepoFolder>): GroupTexts {
  const kept = groupTextsKept.get(group);
  if (kept && kept.own.length === group.members.length) return kept;
  const shared = `${group.name} ${group.github ?? ""}`.toLowerCase();
  const own = group.members.map((member) => `${member.label} ${worktreeName(member)} ${member.id}`.toLowerCase());
  const worktrees: (string | undefined)[] = [];
  const worktree = (index: number) => (worktrees[index] ??= worktreeText(group.members[index]!, group));
  const texts = { shared, own, worktree };
  groupTextsKept.set(group, texts);
  return texts;
}

/// The search rows as they were read before groupTexts kept anything. The oracle of
/// test/project-chooser-search.test.ts.
export function shownRepoRowsScan<T extends RepoFolder>(
  groups: readonly RepoGroup<T>[],
  query: string,
  expanded: ReadonlySet<string>,
): { group: RepoGroup<T>; worktrees: T[] }[] {
  const words = queryWords(query);
  if (words.length === 0)
    return groups.map((group) => ({
      group,
      worktrees: expanded.has(group.key) ? group.members.filter((member) => member !== group.lead) : [],
    }));
  const rows: { group: RepoGroup<T>; worktrees: T[] }[] = [];
  for (const group of groups) {
    const shared = `${group.name} ${group.github ?? ""}`.toLowerCase();
    const own = (member: T) => `${member.label} ${worktreeName(member)} ${member.id}`.toLowerCase();
    const matches = (member: T) => words.every((word) => shared.includes(word) || own(member).includes(word));
    // Named by its own text: a word the repository's name alone does not cover.
    const named = (member: T) =>
      words.some((word) => !shared.includes(word) && worktreeText(member, group).includes(word));
    if (!group.members.some(matches)) continue;
    rows.push({
      group,
      worktrees: group.members.filter((member) => member !== group.lead && matches(member) && named(member)),
    });
  }
  return rows;
}

/// A worktree's own words: its name, branch and the part of its path below what it shares with
/// the repository's other folders.
function worktreeText(member: RepoFolder, group: RepoGroup<RepoFolder>): string {
  const common = commonFolder(group);
  const below = trim(member.id).slice(common.length);
  return `${member.label} ${worktreeName(member)} ${below}`.toLowerCase();
}

/// The folder every member of the group is in, kept per group: a search reads it for each member,
/// and a repository with hundreds of worktrees made each typed letter walk them all again per member.
const commonFolders = new WeakMap<RepoGroup<RepoFolder>, string>();
function commonFolder(group: RepoGroup<RepoFolder>): string {
  const kept = commonFolders.get(group);
  if (kept !== undefined) return kept;
  const members = group.members;
  let common = members.length > 0 ? trim(members[0]!.id) : "";
  for (let i = 1; i < members.length && common; i += 1) {
    const id = trim(members[i]!.id);
    while (common) {
      if (
        id === common ||
        (id.length > common.length && id.charCodeAt(common.length) === 47 && id.startsWith(common))
      ) {
        break;
      }
      const slash = common.lastIndexOf("/");
      common = slash >= 0 ? common.slice(0, slash) : "";
    }
  }
  commonFolders.set(group, common);
  return common;
}
