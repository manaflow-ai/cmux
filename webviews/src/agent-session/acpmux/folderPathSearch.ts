// Path-mode search and disk directory completion for the composer folder popover (FolderPopover.tsx).
// Typing a path (`/`, `/Users/…`, `~`, `~/…`) switches the popover from word search over known
// projects into directory navigation: the exact typed path (`Use /`, `Use /Users/me/fun`) and the
// matching direct subdirectories of its parent (from known folders immediately, plus the host's
// `folder.complete` once the field settles).
import { expandHome, parentOf, type FolderListing } from "./newtab/launchRows";
import type { CompleteFolder } from "./newtab/omnibarReads";
import { hasNativeHost, postNative } from "./native";
import { homeOf } from "./warmFolders";

export type KnownFolder = {
  id: string;
  label: string;
  repo?: { root: string; top?: string; name: string; branch?: string; github?: string };
};

export type FolderPathTarget = {
  /** Trimmed text in the search field. */
  typed: string;
  /** True when the user wrote `~` or `~/…`, so Tab completion keeps the `~` prefix. */
  useTilde: boolean;
  /** True on remote (typically case-sensitive Linux) hosts; false on local macOS. */
  caseSensitive: boolean;
  /** Canonical path submitted when selecting the typed path itself (no trailing slash except `/`). */
  bare: string;
  /** Label shown in `Use {path}` (keeps `~` when typed with `~`; strips redundant trailing slash). */
  displayTyped: string;
  /** Absolute directory whose direct children should be listed, or undefined when unknown. */
  parent: string | undefined;
  /** Child-name prefix within `parent` (`""` when listing all direct children); lowercased unless `caseSensitive`. */
  prefix: string;
  /** True for `/`, `~`, `~/`, or any path ending in `/`: `Use {path}` leads above its children. */
  hasTrailingSlash: boolean;
};

export type FolderPathRow = {
  /** Value submitted to Combobox and `onPick`. */
  value: string;
  /** `"use"` renders `Use {path}` (`[data-use-path]`); `"directory"` renders the folder name (`[data-directory]`). */
  kind: "use" | "directory";
  /** Displayed text: path for `"use"`, directory basename for `"directory"`. */
  label: string;
  /** Known project entry when this directory is already in the user's folder list. */
  known?: KnownFolder;
};

/// True when the trimmed query is a filesystem path (`/…`, `~`, `~/…`).
export function looksLikeFolderPath(typed: string): boolean {
  return typed === "~" || typed.startsWith("~/") || typed.startsWith("/");
}

/// Normalizes redundant slashes while keeping `"/"` intact.
export function normalizeFolderPath(path: string): string {
  const collapsed = path.replace(/\/{2,}/g, "/");
  return collapsed.length > 1 ? collapsed.replace(/\/+$/, "") : collapsed;
}

const SHARED_USERS_DIR = "/users/shared";

function isLocalUserHome(candidate: string): boolean {
  return candidate.toLowerCase() !== SHARED_USERS_DIR;
}

/// Infers this Mac's home folder from the current or known local folders when no explicit `home` prop was given.
/// Prefers `/Users/<name>` (excluding `/Users/Shared`) over `/home/<name>`.
export function inferLocalHome(
  home: string | undefined,
  current: string | undefined,
  folders: readonly { id: string }[],
): string | undefined {
  if (home) return normalizeFolderPath(home);
  let fallback: string | undefined;
  const check = (path: string | undefined): string | undefined => {
    if (!path) return undefined;
    const found = homeOf(path);
    if (!found || !isLocalUserHome(found)) return undefined;
    if (/^\/users\//i.test(found)) return found;
    fallback ??= found;
    return undefined;
  };
  const fromCurrent = check(current);
  if (fromCurrent) return fromCurrent;
  for (const folder of folders) {
    const fromFolder = check(folder.id);
    if (fromFolder) return fromFolder;
  }
  return fallback;
}

function safeParent(path: string | undefined): string | undefined {
  return path && !path.split("/").includes("..") ? path : undefined;
}

/// Parses a path query into the directory to list and the prefix to match within it.
export function folderPathTarget(
  typed: string,
  home: string | undefined,
  remote: boolean,
): FolderPathTarget | undefined {
  if (!looksLikeFolderPath(typed)) return undefined;
  const collapsed = typed.replace(/\/{2,}/g, "/");
  const useTilde = collapsed === "~" || collapsed.startsWith("~/");
  const normalizedHome = !remote && home ? normalizeFolderPath(home) : undefined;
  const caseSensitive = remote;
  if (collapsed === "~" || collapsed === "~/") {
    return {
      typed,
      useTilde: true,
      caseSensitive,
      bare: normalizedHome ?? "~",
      displayTyped: "~",
      parent: safeParent(normalizedHome),
      prefix: "",
      hasTrailingSlash: true,
    };
  }
  if (useTilde) {
    const hasTrailingSlash = collapsed.endsWith("/");
    const displayTyped = hasTrailingSlash ? collapsed.replace(/\/+$/, "") || "~" : collapsed;
    if (!normalizedHome) {
      return {
        typed,
        useTilde: true,
        caseSensitive,
        bare: displayTyped,
        displayTyped,
        parent: undefined,
        prefix: "",
        hasTrailingSlash,
      };
    }
    const expanded = expandHome(collapsed, normalizedHome);
    const bare = normalizeFolderPath(expanded);
    const parent = safeParent(hasTrailingSlash ? bare : parentOf(expanded));
    const rawPrefix = hasTrailingSlash ? "" : expanded.slice(expanded.lastIndexOf("/") + 1);
    return {
      typed,
      useTilde: true,
      caseSensitive,
      bare,
      displayTyped,
      parent,
      prefix: caseSensitive ? rawPrefix : rawPrefix.toLowerCase(),
      hasTrailingSlash,
    };
  }
  const hasTrailingSlash = collapsed === "/" || collapsed.endsWith("/");
  const bare = normalizeFolderPath(collapsed);
  const parent = safeParent(hasTrailingSlash ? bare : parentOf(collapsed));
  const rawPrefix = hasTrailingSlash ? "" : collapsed.slice(collapsed.lastIndexOf("/") + 1);
  return {
    typed,
    useTilde: false,
    caseSensitive,
    bare,
    displayTyped: bare,
    parent,
    prefix: caseSensitive ? rawPrefix : rawPrefix.toLowerCase(),
    hasTrailingSlash,
  };
}

function splitSegments(path: string): string[] {
  return path === "/" ? [] : path.slice(1).split("/").filter(Boolean);
}

/// Builds the ordered path-mode rows for `target`: direct child directories matching `target.prefix`
/// (from `knownFolders` and `listing`), plus `Use {path}` either first (after a trailing slash) or
/// after matches when the typed path is not already an exact match.
export function folderPathRows(
  target: FolderPathTarget,
  knownFolders: readonly KnownFolder[],
  listing: FolderListing | undefined,
): FolderPathRow[] {
  const fold = (value: string) => (target.caseSensitive ? value : value.toLowerCase());
  const children = new Map<string, { value: string; label: string; known?: KnownFolder }>();
  const parent = target.parent;
  if (parent) {
    const parentSegments = splitSegments(parent);
    const parentFolded = parentSegments.map(fold);
    const base = parent === "/" ? "" : parent;

    // Direct children and intermediate path segments from already-known folders appear immediately,
    // before the debounced `folder.complete` reply lands (and on remote hosts without `folder.complete`).
    for (const folder of knownFolders) {
      const normalized = normalizeFolderPath(folder.id);
      if (!normalized.startsWith("/")) continue;
      const segments = splitSegments(normalized);
      if (segments.length <= parentSegments.length) continue;
      let underParent = true;
      for (let i = 0; i < parentSegments.length; i += 1) {
        if (fold(segments[i]!) !== parentFolded[i]) {
          underParent = false;
          break;
        }
      }
      if (!underParent) continue;
      const name = segments[parentSegments.length]!;
      const key = fold(name);
      if (!key.startsWith(target.prefix)) continue;
      const isDirect = segments.length === parentSegments.length + 1;
      const childPath = isDirect ? normalized : `/${segments.slice(0, parentSegments.length + 1).join("/")}`;
      const existing = children.get(key);
      if (isDirect) {
        children.set(key, { value: normalized, label: name, known: folder });
      } else if (!existing) {
        children.set(key, { value: childPath, label: name });
      }
    }

    if (listing && listing.parent === parent) {
      for (const name of listing.folders) {
        if (!name) continue;
        const key = fold(name);
        if (!key.startsWith(target.prefix) || children.has(key)) continue;
        children.set(key, { value: `${base}/${name}`, label: name });
      }
    }
  }

  const directories = [...children.values()].sort((a, b) => {
    if (target.prefix) {
      const aExact = fold(a.label) === target.prefix;
      const bExact = fold(b.label) === target.prefix;
      if (aExact !== bExact) return aExact ? -1 : 1;
    }
    return a.label.localeCompare(b.label, undefined, { numeric: true, sensitivity: "base" });
  });

  const directoryRows: FolderPathRow[] = directories.map((entry) => ({
    value: entry.value,
    kind: "directory",
    label: entry.label,
    ...(entry.known ? { known: entry.known } : {}),
  }));

  const useRow: FolderPathRow = {
    value: target.bare,
    kind: "use",
    label: target.displayTyped,
  };

  if (target.hasTrailingSlash) {
    return [useRow, ...directoryRows];
  }
  const bareFolded = fold(target.bare);
  const hasExact = directoryRows.some((row) => fold(row.value) === bareFolded);
  return hasExact ? directoryRows : [...directoryRows, useRow];
}

/// Tab completion text for a folder suggestion. In path mode, appends a trailing `/` (and keeps `~`
/// when typed with `~`) so pressing Tab steps into the completed directory. Outside path mode, keeps
/// the full path as-is.
export function folderPathCompletion(
  value: string,
  target: FolderPathTarget | undefined,
  home: string | undefined,
): string {
  if (!target || value.startsWith("\u0000")) return value;
  let shown = value;
  if (target.useTilde && home) {
    const normalizedHome = normalizeFolderPath(home);
    const homeSegments = splitSegments(normalizedHome);
    const valueSegments = splitSegments(normalizeFolderPath(shown));
    const fold = (segment: string) => (target.caseSensitive ? segment : segment.toLowerCase());
    if (
      valueSegments.length >= homeSegments.length &&
      homeSegments.every((segment, index) => fold(valueSegments[index]!) === fold(segment))
    ) {
      const tail = valueSegments.slice(homeSegments.length);
      shown = tail.length === 0 ? "~" : `~/${tail.join("/")}`;
    }
  }
  return shown.endsWith("/") ? shown : `${shown}/`;
}

/// Default `folder.complete` caller through the page's native bridge.
export const completeNativeFolder: CompleteFolder = (path) => {
  if (!hasNativeHost()) return Promise.resolve(undefined);
  return postNative<{ folders?: unknown }>("folder.complete", { path })
    .then((reply) => {
      const folders = reply?.folders;
      return Array.isArray(folders) ? folders.filter((name): name is string => typeof name === "string") : undefined;
    })
    .catch(() => undefined);
};
