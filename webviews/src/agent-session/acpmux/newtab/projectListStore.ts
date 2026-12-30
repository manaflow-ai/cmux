// The host's project list (`project.list`: folders and their repositories), kept for the next page's
// first frame. A New Tab page that just mounted has no list until the host answers, so its folder menu
// listed only the folders its chats named, by their folder's name and with no repository: a clone of
// GitHub's `cmux-workspace` in `~/cmux` read "cmux", and the folders only the project list holds were
// gone. Every agent page of this Mac shares one website data store (newtab/chatStore.ts), so a page
// writes the newest answer it received and the next page draws it until its own answer replaces it.
// Only pages that list this Mac's folders read or write it (`sharesChatList`).

const KEY = "cmux.acpmux.newTab.projects.v1";
/// More than a picker lists (AgentPaneOmnibar.maximumEntries); a bound on what one write holds.
const MAX_PROJECTS = 500;
/// The most text a read parses.
const MAX_TEXT = 512 * 1024;

export type StoredProjectList = { projects: string[]; repos: Record<string, unknown> };

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage;
  } catch {
    return undefined;
  }
}

const projectListCache = new WeakMap<object, { raw: string; value: StoredProjectList | undefined }>();

function cloneJsonValue(value: unknown): unknown {
  if (!value || typeof value !== "object") return value;
  if (Array.isArray(value)) {
    const out: unknown[] = [];
    for (let i = 0; i < value.length; i += 1) out.push(cloneJsonValue(value[i]));
    return out;
  }
  const source = value as Record<string, unknown>;
  const copy: Record<string, unknown> = {};
  for (const k in source) {
    if (!Object.prototype.hasOwnProperty.call(source, k) || k === "__proto__") continue;
    const v = source[k];
    if (v !== undefined) copy[k] = cloneJsonValue(v);
  }
  return copy;
}

function cloneProjectList(entry: StoredProjectList): StoredProjectList {
  return {
    projects: entry.projects.slice(),
    repos: cloneJsonValue(entry.repos) as Record<string, unknown>,
  };
}

/// The last answer a page of this Mac kept, or undefined when none is kept or it is malformed.
export function storedProjectList(): StoredProjectList | undefined {
  let store: Storage | undefined;
  let raw: string | null | undefined;
  try {
    store = storage();
    raw = store?.getItem(KEY);
  } catch {
    return undefined;
  }
  // A write holds at most MAX_PROJECTS short paths; anything far larger is not this store's, and is
  // not parsed on a page's first render.
  if (!store || !raw || raw.length > MAX_TEXT) return undefined;
  const cached = projectListCache.get(store);
  if (cached && cached.raw === raw) return cached.value ? cloneProjectList(cached.value) : undefined;
  let parsed: StoredProjectList | undefined;
  try {
    const value = JSON.parse(raw) as Partial<StoredProjectList> | null;
    if (value && Array.isArray(value.projects)) {
      const projects = value.projects.filter((path): path is string => typeof path === "string" && path.length > 0);
      const repos = value.repos && typeof value.repos === "object" && !Array.isArray(value.repos) ? value.repos : {};
      if (projects.length > 0) parsed = { projects, repos };
    }
  } catch {
    parsed = undefined;
  }
  projectListCache.set(store, { raw, value: parsed });
  return parsed ? cloneProjectList(parsed) : undefined;
}

/// Keeps a `project.list` answer of this Mac. An empty answer keeps nothing: a page the host has not
/// wired yet answers none, and the next page should still start from the real list.
export function storeProjectList(answer: { projects?: unknown; repos?: unknown } | undefined): void {
  const projects: string[] = [];
  if (Array.isArray(answer?.projects)) {
    for (let i = 0; i < answer.projects.length && projects.length < MAX_PROJECTS; i += 1) {
      const path = answer.projects[i];
      if (typeof path === "string" && path.length > 0) projects.push(path);
    }
  }
  if (projects.length === 0) return;
  const given =
    answer?.repos && typeof answer.repos === "object" && !Array.isArray(answer.repos)
      ? (answer.repos as Record<string, unknown>)
      : undefined;
  const repos: Record<string, unknown> = {};
  if (given) {
    for (let i = 0; i < projects.length; i += 1) {
      const path = projects[i]!;
      if (path !== "__proto__" && Object.prototype.hasOwnProperty.call(given, path)) {
        const repo = given[path];
        if (repo !== undefined) repos[path] = repo;
      }
    }
  }
  const text = JSON.stringify({ projects, repos });
  try {
    const store = storage();
    if (!store) return;
    const prevRaw = store.getItem(KEY);
    if (prevRaw !== text) store.setItem(KEY, text);
    if (text.length <= MAX_TEXT) {
      const cached = projectListCache.get(store);
      if (prevRaw === text && cached && cached.raw === text) return;
      projectListCache.set(store, {
        raw: text,
        value: cloneProjectList({ projects, repos }),
      });
    } else {
      projectListCache.delete(store);
    }
  } catch {
    // A full or blocked store leaves each page its own list, as before.
  }
}
