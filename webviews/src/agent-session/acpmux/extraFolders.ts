// A new chat's extra folders: the folders it sees beside its own (acpmux `session/new`
// `additionalDirectories`, cmux#32811). Leo, 2026-11-03: "being able to have chatgpt (and in this
// case, any harnesses) see whatever folders/files would be cool" and "and you can also just start
// with nothing". The project stays the chat's cwd; with no project the chat starts in its private
// folder and these sit beside it. The paths are the machine's the chat runs on, so a list belongs
// to one machine: a pick of another machine starts over.

/// The most folders acpmux takes for one chat (hub/additional_dirs.rs `MAX_DIRS`).
export const MAX_EXTRA_FOLDERS = 64;

/// The folders a new chat holds before its first send, and the machine they are on (`local` for
/// this Mac, else the peer or Cloud machine's id, as the composer's machine control names it).
export type ExtraFolderDraft = { machine: string; folders: readonly string[] };

/// What the composer's folder menu needs to list, add and remove a new chat's extra folders.
export type ExtraFolderRows = {
  folders: readonly string[];
  onAdd(path: string): void;
  onRemove(path: string): void;
};

const NONE: readonly string[] = [];

/// `path` without trailing slashes (`/` stays `/`).
export function trimFolder(path: string): string {
  const trimmed = path.trim();
  const len = trimmed.length;
  if (len === 0) return "";
  let end = len;
  while (end > 0 && trimmed.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return "/";
  return end === len ? trimmed : trimmed.slice(0, end);
}

function isNormalizedExtraFolder(folder: string): boolean {
  return folder.length > 1 && folder.charCodeAt(0) === 47 && folder.indexOf("\0") === -1;
}

/// An absolute path acpmux can take: starts with `/`, no NUL, not just `/`.
export function isExtraFolderPath(path: string): boolean {
  return isNormalizedExtraFolder(trimFolder(path));
}

/// `folders` with `path` added at the end: absolute, without trailing slashes, each once, never the
/// chat's own folder `cwd`, at most ``MAX_EXTRA_FOLDERS``. Returns `folders` itself when nothing changed.
export function addExtraFolder(folders: readonly string[], path: string, cwd?: string): readonly string[] {
  if (folders.length >= MAX_EXTRA_FOLDERS) return folders;
  const folder = trimFolder(path);
  if (!isNormalizedExtraFolder(folder)) return folders;
  if (cwd !== undefined && trimFolder(cwd) === folder) return folders;
  for (let i = 0; i < folders.length; i += 1) {
    if (folders[i] === folder) return folders;
  }
  return [...folders, folder];
}

/// `folders` without `path`. Returns `folders` itself when it was not there.
export function removeExtraFolder(folders: readonly string[], path: string): readonly string[] {
  const folder = trimFolder(path);
  const first = folders.indexOf(folder);
  if (first < 0) return folders;
  const out: string[] = [];
  for (let i = 0; i < first; i += 1) out.push(folders[i]!);
  for (let i = first + 1; i < folders.length; i += 1) {
    const candidate = folders[i]!;
    if (candidate !== folder) out.push(candidate);
  }
  return out;
}

/// The draft's folders while `machine` is the one picked; none for another machine (its paths
/// mean nothing there) or without a draft.
export function draftFolders(draft: ExtraFolderDraft | undefined, machine: string): readonly string[] {
  return draft && draft.machine === machine ? draft.folders : NONE;
}

/// The `additionalDirectories` of a `session/new` in `cwd`: the folders other than `cwd`, valid and
/// each once; undefined for none, so the field is left out.
export function extraFoldersParam(folders: readonly string[] | undefined, cwd?: string): string[] | undefined {
  if (!folders || folders.length === 0) return undefined;
  const normCwd = cwd !== undefined ? trimFolder(cwd) : undefined;
  const out: string[] = [];
  let seen: Set<string> | undefined;
  for (let i = 0; i < folders.length; i += 1) {
    const folder = trimFolder(folders[i]!);
    if (!isNormalizedExtraFolder(folder) || folder === normCwd) continue;
    if (out.length < 8) {
      let dup = false;
      for (let j = 0; j < out.length; j += 1) {
        if (out[j] === folder) {
          dup = true;
          break;
        }
      }
      if (dup) continue;
    } else {
      if (!seen) seen = new Set(out);
      if (seen.has(folder)) continue;
      seen.add(folder);
    }
    out.push(folder);
    if (out.length >= MAX_EXTRA_FOLDERS) break;
  }
  return out.length > 0 ? out : undefined;
}

/// The folders a session summary lists beside its own (acpmux `additionalDirectories`,
/// hub/views.rs). The same array when it is already a clean list of strings, so a snapshot
/// that did not change it keeps its identity; undefined for none or a malformed field.
export function summaryExtraFolders(value: unknown): readonly string[] | undefined {
  if (!Array.isArray(value) || value.length === 0) return undefined;
  let clean: string[] | undefined;
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (typeof item === "string" && item.length > 0) {
      if (clean !== undefined) clean.push(item);
    } else if (clean === undefined) {
      clean = value.slice(0, i) as string[];
    }
  }
  if (clean === undefined) return value as string[];
  return clean.length > 0 ? clean : undefined;
}

/// A folder's name for a row: its last path component.
export function extraFolderName(path: string): string {
  const folder = trimFolder(path);
  const slash = folder.lastIndexOf("/");
  if (slash < 0) return folder;
  return folder.slice(slash + 1) || folder;
}

/// The extra folders draft and its change callback (ComposerContext `extraFolders`).
export type ExtraFolderControl = {
  draft?: ExtraFolderDraft;
  onChange(next: ExtraFolderDraft | undefined): void;
};

/// The draft as the pane's client sees it: folders of the pane's own machine (`paneMachine`, the
/// composer's name for a pane that runs on a Cloud or peer machine) are `local` to it, since a
/// start there names no peer.
export function ownMachineFolders(
  draft: ExtraFolderDraft | undefined,
  paneMachine: string,
): ExtraFolderDraft | undefined {
  return draft && draft.machine === paneMachine ? { ...draft, machine: "local" } : draft;
}
