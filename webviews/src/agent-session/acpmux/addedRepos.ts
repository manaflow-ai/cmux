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

function isAddedRepo(value: unknown): value is AddedRepo {
  const repo = value as Partial<AddedRepo> | null;
  return (
    typeof repo?.fullName === "string" &&
    /^[^/\s]+\/[^/\s]+$/.test(repo.fullName) &&
    typeof repo.at === "number" &&
    Number.isFinite(repo.at)
  );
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
      if (cachedStored && cachedStored.raw === text) {
        return cachedStored.list.map((repo) => ({ fullName: repo.fullName, private: repo.private, at: repo.at }));
      }
      storeRaw = text;
      stored = text ? JSON.parse(text) : [];
    }
  } catch {
    storeRaw = undefined;
    stored = memory;
  }
  const list = Array.isArray(stored)
    ? stored
        .filter(isAddedRepo)
        .map((repo) => ({ fullName: repo.fullName, private: repo.private === true, at: repo.at }))
    : [];
  list.sort((a, b) => b.at - a.at);
  if (storeRaw !== undefined) {
    cachedStored = { raw: storeRaw, list };
    return list.map((repo) => ({ fullName: repo.fullName, private: repo.private, at: repo.at }));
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
    const sorted = next.map((repo) => ({ fullName: repo.fullName, private: repo.private === true, at: repo.at }));
    sorted.sort((a, b) => b.at - a.at);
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
    void Promise.resolve(direct ? direct(params) : postNative("newTab.remember", params)).catch(() => undefined);
  } catch {
    // No bridge (a test page): this page still keeps it.
  }
}

/// The person added `repo` as a project, or picked it again: it becomes the newest.
export function rememberAddedRepo(repo: { fullName: string; private: boolean }, at = Date.now()): void {
  const key = repo.fullName.toLowerCase();
  const added = { fullName: repo.fullName, private: repo.private, at };
  write([added, ...readAddedRepos().filter((other) => other.fullName.toLowerCase() !== key)].slice(0, MAX_REPOS));
  postToApp(added);
}

/// The app's copy (`lastPicks.addedRepos` in the New Tab context, `addedRepos` in a chat page's
/// `newTab.cloudPick` reply) seeds this page: per repository, the newer use wins.
export function seedAddedRepos(value: unknown): void {
  if (!Array.isArray(value)) return;
  const fromApp = value.filter(isAddedRepo);
  if (!fromApp.length) return;
  const kept = readAddedRepos();
  const byName = new Map(kept.map((repo) => [repo.fullName.toLowerCase(), repo]));
  let changed = false;
  for (const repo of fromApp) {
    const key = repo.fullName.toLowerCase();
    const mine = byName.get(key);
    if (mine && mine.at >= repo.at) continue;
    byName.set(key, { fullName: repo.fullName, private: repo.private === true, at: repo.at });
    changed = true;
  }
  if (!changed) return;
  write([...byName.values()].sort((a, b) => b.at - a.at).slice(0, MAX_REPOS));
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
  return folderUseTime(folder.replace(/(.)\/+$/, "$1"));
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
