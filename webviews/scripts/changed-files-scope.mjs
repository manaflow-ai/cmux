import { lstatSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const WEBVIEW_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const SELF_PATH = "webviews/scripts/changed-files-scope.mjs";

/**
 * Normalize a repo-relative path entry to POSIX form with `./`, `//`, and `..` resolved.
 * @param {string} raw
 * @returns {string}
 */
function normalizeRepoPath(raw) {
  const normalized = path.posix.normalize(raw.trim().replaceAll("\\", "/"));
  return normalized.startsWith("./") ? normalized.slice(2) : normalized;
}

/**
 * Read and normalize the repo-relative changed-file list from `CMUX_WEB_LINT_CHANGED_FILES`.
 *
 * Returns `null` (meaning fall back to a full-tree scan) when:
 *   - `listPath` is unset, missing, a directory, or unreadable, OR
 *   - any changed path normalizes to an entry in `globalInputs` (or this helper itself).
 *
 * @param {string | undefined} listPath
 * @param {readonly string[]} globalInputs Repo-relative paths whose change requires a full scan.
 * @returns {string[] | null}
 */
export function readChangedRepoPaths(listPath, globalInputs) {
  if (!listPath) return null;
  let raw;
  try {
    raw = readFileSync(listPath, "utf8");
  } catch {
    return null;
  }
  const globals = new Set([SELF_PATH, ...globalInputs.map(normalizeRepoPath)]);
  /** @type {string[]} */
  const repoPaths = [];
  const seen = new Set();
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const norm = normalizeRepoPath(trimmed);
    if (globals.has(norm)) return null;
    if (!seen.has(norm)) {
      seen.add(norm);
      repoPaths.push(norm);
    }
  }
  return repoPaths;
}

/**
 * Under the fast gates (`CMUX_WEB_LINT_CHANGED_FILES`, matching `check-stable-ref-reads.mjs`),
 * read the repo-relative changed-file list and return deduplicated `webviews/`-relative paths
 * that exist as regular files strictly inside `webviews/` (non-symlinks, matching `readdirSync`).
 *
 * Returns `null` (meaning fall back to a full-tree scan) when:
 *   - `listPath` is unset, missing, a directory, or unreadable, OR
 *   - any changed path normalizes to an entry in `globalInputs` (or this helper itself).
 *
 * @param {string | undefined} listPath
 * @param {readonly string[]} globalInputs Repo-relative paths whose change requires a full scan.
 * @returns {string[] | null}
 */
export function changedWebviewsFiles(listPath, globalInputs) {
  const repoPaths = readChangedRepoPaths(listPath, globalInputs);
  if (repoPaths === null) return null;
  /** @type {string[]} */
  const out = [];
  for (const rel of repoPaths) {
    if (!rel.startsWith("webviews/")) continue;
    const inside = rel.slice("webviews/".length);
    if (!inside) continue;
    const abs = path.resolve(WEBVIEW_ROOT, inside);
    const back = path.relative(WEBVIEW_ROOT, abs);
    if (!back || back.startsWith("..") || path.isAbsolute(back)) continue;
    let isRegularFile = false;
    try {
      isRegularFile = lstatSync(abs).isFile();
    } catch {
      continue;
    }
    if (!isRegularFile) continue;
    out.push(inside);
  }
  return out;
}

/**
 * Partition changed `webviews/` paths into existing regular files and deleted/missing paths
 * strictly inside `webviews/`, alongside the normalized `repoPaths`.
 *
 * Returns `null` (meaning fall back to a full-tree scan) when:
 *   - `readChangedRepoPaths` returns `null`, OR
 *   - any changed path inside `webviews/` exists as a non-regular file (e.g. symlink/directory)
 *     or fails `lstatSync` with an error other than `ENOENT`/`ENOTDIR`.
 *
 * @param {string | undefined} listPath
 * @param {readonly string[]} globalInputs Repo-relative paths whose change requires a full scan.
 * @returns {{ existing: string[]; missing: string[]; repoPaths: string[] } | null}
 */
export function changedWebviewsFileStates(listPath, globalInputs) {
  const repoPaths = readChangedRepoPaths(listPath, globalInputs);
  if (repoPaths === null) return null;
  /** @type {string[]} */
  const existing = [];
  /** @type {string[]} */
  const missing = [];
  for (const rel of repoPaths) {
    if (!rel.startsWith("webviews/")) continue;
    const inside = rel.slice("webviews/".length);
    if (!inside) continue;
    const abs = path.resolve(WEBVIEW_ROOT, inside);
    const back = path.relative(WEBVIEW_ROOT, abs);
    if (!back || back.startsWith("..") || path.isAbsolute(back)) continue;
    try {
      const st = lstatSync(abs);
      if (st.isFile()) existing.push(inside);
      else return null;
    } catch (err) {
      const code = /** @type {NodeJS.ErrnoException} */ (err)?.code;
      if (code === "ENOENT" || code === "ENOTDIR") missing.push(inside);
      else return null;
    }
  }
  return { existing, missing, repoPaths };
}

/**
 * Subset a ratchet baseline map to only entries whose file key is in `allowedFiles`.
 *
 * @param {Map<string, number>} baseline
 * @param {ReadonlySet<string>} allowedFiles
 * @param {(key: string) => string} [keyToFile]
 * @returns {Map<string, number>}
 */
export function filterBaselineForFiles(baseline, allowedFiles, keyToFile = (k) => k) {
  /** @type {Map<string, number>} */
  const out = new Map();
  for (const [key, count] of baseline) {
    if (allowedFiles.has(keyToFile(key))) out.set(key, count);
  }
  return out;
}
