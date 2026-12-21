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
  if (!listPath) return null;
  let raw;
  try {
    raw = readFileSync(listPath, "utf8");
  } catch {
    return null;
  }
  const globals = new Set([SELF_PATH, ...globalInputs.map(normalizeRepoPath)]);
  const repoPaths = raw
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
    .map(normalizeRepoPath);
  if (repoPaths.some((file) => globals.has(file))) return null;
  /** @type {string[]} */
  const out = [];
  const seen = new Set();
  for (const rel of repoPaths) {
    if (!rel.startsWith("webviews/")) continue;
    const inside = rel.slice("webviews/".length);
    if (!inside || seen.has(inside)) continue;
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
    seen.add(inside);
    out.push(inside);
  }
  return out;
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
