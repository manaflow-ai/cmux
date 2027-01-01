// The GitHub repositories the person added as a project (Add project… → GitHub), for the folder menu's one
// recent list (cmux#53226): the menu lists these, never every repository on the account, mixed with the folders
// by when each was last used. A repository with a folder of its own in the list (this Mac's clone of it, named
// by its `origin`) is that folder's row, never a second one.
//
// Kept in the page's storage, shared by this launch's pages; read only when the menu opens. That storage ends with
// the launch (agent pages run in an in-memory profile), so each add also goes to the app (`newTab.remember`
// `addedRepo`, AgentPaneLastPicks `addedRepos`), whose copy seeds the page again after a relaunch or an update
// (`seedAddedRepos`). Without it a repository added before a relaunch was gone from the menu's recent list.

import { postNative } from "./native";

export type AddedRepo = { fullName: string; private: boolean; at: number };

const KEY = "cmux.acpmux.addedGitHubRepos.v1";
/// The repositories kept; the least recently used goes first.
const MAX_REPOS = 50;

// This page's copy, for a store that is missing or refuses a write.
let memory: AddedRepo[] = [];
let cachedStored: { raw: string | null; list: readonly AddedRepo[] } | undefined;

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage ?? (globalThis as { window?: { localStorage?: Storage } }).window?.localStorage;
  } catch {
    return undefined;
  }
}

const REPO_FULL_NAME_RE = /^[^/\s]+\/[^/\s]+$/;
const SWALLOW = () => undefined;
const TRAILING_SLASHES_RE = /(.)\/+$/;

function isAddedRepo(value: unknown): value is AddedRepo {
  const repo = value as Partial<AddedRepo> | null;
  return (
    typeof repo?.fullName === "string" &&
    REPO_FULL_NAME_RE.test(repo.fullName) &&
    typeof repo.at === "number" &&
    Number.isFinite(repo.at)
  );
}

function cloneRepos(list: readonly AddedRepo[]): AddedRepo[] {
  const out: AddedRepo[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const repo = list[i]!;
    out.push({ fullName: repo.fullName, private: repo.private, at: repo.at });
  }
  return out;
}

/// The added repositories, most recently used first.
export function readAddedRepos(): AddedRepo[] {
  // This page's copy only when there is no store to read: an empty store is an empty list (forgotten
  // by another page, or cleared).
  let stored: unknown = memory;
  let storeRaw: string | null | undefined;
  try {
    const store = storage();
    if (store) {
      const text = store.getItem(KEY);
      if (cachedStored && cachedStored.raw === text) return cloneRepos(cachedStored.list);
      storeRaw = text;
      stored = text ? JSON.parse(text) : [];
    }
  } catch {
    storeRaw = undefined;
    stored = memory;
  }
  const list: AddedRepo[] = [];
  if (Array.isArray(stored)) {
    for (let i = 0; i < stored.length; i += 1) {
      const repo = stored[i];
      if (isAddedRepo(repo)) list.push({ fullName: repo.fullName, private: repo.private === true, at: repo.at });
    }
  }
  if (list.length > 1) list.sort((a, b) => b.at - a.at);
  if (storeRaw !== undefined) {
    cachedStored = { raw: storeRaw, list };
    return cloneRepos(list);
  }
  return list;
}

function write(next: AddedRepo[]): void {
  memory = next;
  cachedStored = undefined;
  try {
    const store = storage();
    if (!store) return;
    const raw = JSON.stringify(next);
    if (store.getItem(KEY) !== raw) store.setItem(KEY, raw);
    const sorted: AddedRepo[] = [];
    for (let i = 0; i < next.length; i += 1) {
      const repo = next[i]!;
      sorted.push({ fullName: repo.fullName, private: repo.private === true, at: repo.at });
    }
    if (sorted.length > 1) sorted.sort((a, b) => b.at - a.at);
    cachedStored = { raw, list: sorted };
  } catch {
    // A full or blocked store: this page's copy still lists it.
  }
}

/// Tells the app about an add, so it outlives the page's storage.
function postToApp(repo: AddedRepo): void {
  const params = { addedRepo: { fullName: repo.fullName, private: repo.private, at: repo.at } };
  try {
    const direct = globalThis.window?.cmuxAcpmuxActions?.["newTab.remember"];
    void Promise.resolve(direct ? direct(params) : postNative("newTab.remember", params)).catch(SWALLOW);
  } catch {
    // No bridge (a test page): this page still keeps it.
  }
}

/// The person added `repo` as a project, or picked it again: it becomes the newest.
export function rememberAddedRepo(repo: { fullName: string; private: boolean }, at = Date.now()): void {
  const key = repo.fullName.toLowerCase();
  const added = { fullName: repo.fullName, private: repo.private, at };
  const existing = readAddedRepos();
  const next: AddedRepo[] = [added];
  for (let i = 0; i < existing.length && next.length < MAX_REPOS; i += 1) {
    const other = existing[i]!;
    if (other.fullName.toLowerCase() !== key) next.push(other);
  }
  write(next);
  postToApp(added);
}

/// The app's copy (`lastPicks.addedRepos` in the New Tab context, `addedRepos` in a chat page's
/// `newTab.cloudPick` reply) seeds this page: per repository, the newer use wins.
export function seedAddedRepos(value: unknown): void {
  if (!Array.isArray(value) || value.length === 0) return;
  let byName: Map<string, AddedRepo> | undefined;
  let changed = false;
  for (let i = 0; i < value.length; i += 1) {
    const repo = value[i];
    if (!isAddedRepo(repo)) continue;
    if (!byName) {
      byName = new Map<string, AddedRepo>();
      const kept = readAddedRepos();
      for (let j = 0; j < kept.length; j += 1) {
        const entry = kept[j]!;
        byName.set(entry.fullName.toLowerCase(), entry);
      }
    }
    const key = repo.fullName.toLowerCase();
    const mine = byName.get(key);
    if (mine && mine.at >= repo.at) continue;
    byName.set(key, { fullName: repo.fullName, private: repo.private === true, at: repo.at });
    changed = true;
  }
  if (!changed || !byName) return;
  const merged = Array.from(byName.values());
  if (merged.length > 1) merged.sort((a, b) => b.at - a.at);
  if (merged.length > MAX_REPOS) merged.length = MAX_REPOS;
  write(merged);
}

/// Forgets every added repository (tests).
export function forgetAddedRepos(): void {
  memory = [];
  cachedStored = undefined;
  try {
    storage()?.removeItem(KEY);
  } catch {
    // Nothing kept.
  }
}

/// When this Mac's chats last worked in a folder (App's `FolderRecency`), for ordering the added repositories
/// among the folders. Read only while the menu is open, so a chat working never draws a closed menu again.
let folderUseTime: (folder: string) => number | undefined = () => undefined;

export function setFolderUseTimes(read: (folder: string) => number | undefined): void {
  folderUseTime = read;
}

export function folderUsedAt(folder: string): number | undefined {
  return folderUseTime(folder.endsWith("/") ? folder.replace(TRAILING_SLASHES_RE, "$1") : folder);
}

/// Merges the added repositories (and recent Cloud folders), newest first, into the folder blocks (newest first,
/// each with the time its newest folder was used): each goes before the first block used before it. A block with
/// no known time (a folder no chat here worked in) is older than any of them.
export function mergeByRecentUse<B>(
  blocks: readonly { block: B; at: number | undefined }[],
  repos: readonly { repo: { at: number }; block: B }[],
): B[] {
  const merged: B[] = [];
  let next = 0;
  for (const { block, at } of blocks) {
    while (next < repos.length && repos[next]!.repo.at > (at ?? -Infinity)) merged.push(repos[next++]!.block);
    merged.push(block);
  }
  while (next < repos.length) merged.push(repos[next++]!.block);
  return merged;
}
