/**
 * Per-file collapse state set from a file header's caret, remembered with the
 * other viewer preferences (see viewer-prefs.ts). Entries are keyed by
 * repository root and path so a collapsed `README.md` in one repository does
 * not collapse it in another. The list is ordered oldest first and capped, so
 * the stored preference cannot grow without bound.
 */
export const MAX_COLLAPSED_FILES = 500;

const keySeparator = "\u0000";

export function collapsedFileKey(repoRoot: string, path: string): string {
  return `${repoRoot}${keySeparator}${path}`;
}

/** Returns `keys` with `key` removed, then re-added at the end when `collapsed`. */
export function withCollapsedFile(keys: readonly string[], key: string, collapsed: boolean): string[] {
  const next = keys.filter((entry) => entry !== key);
  if (collapsed) {
    next.push(key);
  }
  return next.length > MAX_COLLAPSED_FILES ? next.slice(next.length - MAX_COLLAPSED_FILES) : next;
}

export function sanitizeCollapsedFiles(raw: unknown): string[] | undefined {
  if (!Array.isArray(raw)) {
    return undefined;
  }
  const seen = new Set<string>();
  const unique: string[] = [];
  for (let i = 0; i < raw.length; i += 1) {
    const entry = raw[i];
    if (typeof entry === "string" && entry.length <= 4096 && entry.includes(keySeparator) && !seen.has(entry)) {
      seen.add(entry);
      unique.push(entry);
    }
  }
  return unique.length > MAX_COLLAPSED_FILES ? unique.slice(unique.length - MAX_COLLAPSED_FILES) : unique;
}
