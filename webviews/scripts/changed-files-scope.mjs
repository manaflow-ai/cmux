import { existsSync, readFileSync, statSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const WEBVIEW_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const SELF_PATH = "webviews/scripts/changed-files-scope.mjs";

/**
 * Under the fast gates (`CMUX_WEB_LINT_CHANGED_FILES`, matching `check-stable-ref-reads.mjs`),
 * read the repo-relative changed-file list and return deduplicated `webviews/`-relative paths
 * that exist as regular files on disk.
 *
 * Returns `null` (meaning fall back to a full-tree scan) when:
 *   - `listPath` is unset or missing on disk, OR
 *   - any changed path is in `globalInputs` (or is this helper itself).
 *
 * @param {string | undefined} listPath
 * @param {readonly string[]} globalInputs Repo-relative paths whose change requires a full scan.
 * @returns {string[] | null}
 */
export function changedWebviewsFiles(listPath, globalInputs) {
  if (!listPath || !existsSync(listPath)) return null;
  const globals = new Set([SELF_PATH, ...globalInputs]);
  const repoPaths = readFileSync(listPath, "utf8")
    .split("\n")
    .map((line) => line.trim().replaceAll("\\", "/"))
    .filter(Boolean);
  if (repoPaths.some((file) => globals.has(file))) return null;
  /** @type {string[]} */
  const out = [];
  const seen = new Set();
  for (const rel of repoPaths) {
    if (!rel.startsWith("webviews/")) continue;
    const inside = rel.slice("webviews/".length);
    if (!inside || seen.has(inside)) continue;
    const abs = path.join(WEBVIEW_ROOT, inside);
    if (!existsSync(abs) || !statSync(abs).isFile()) continue;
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
