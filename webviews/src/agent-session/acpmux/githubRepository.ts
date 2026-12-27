/**
 * Normalize a git remote to the GitHub repository identity used by project
 * grouping (`owner/name`). Hosts from older builds returned the complete
 * remote URL while newer hosts already return the short identity; accepting
 * both keeps the project picker from showing the same checkout twice.
 */
const SCP_GITHUB_RE = /^git@github\.com:([^\s]+)$/i;
const FAST_GITHUB_HTTPS_RE = /^https?:\/\/(?:www\.)?github\.com(\/[^?#\\@:]+)(?:[?#].*)?$/i;
const REMOTE_SCHEME_RE = /^(?:https?|ssh|git):\/\//i;
const GITHUB_HOST_RE = /^(?:www\.)?github\.com$/i;
const BARE_GITHUB_RE = /^github\.com\//i;
const EDGE_SLASH_RE = /^\/+|\/+$/g;
const DOT_GIT_RE = /\.git$/i;
const PART_RE = /^[\w.-]+$/;

const isValidPart = (part: string | undefined) => !!part && part !== "." && part !== ".." && PART_RE.test(part);

export function githubRepository(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const text = value.trim();
  if (!text) return undefined;

  let path: string;
  const scp = SCP_GITHUB_RE.exec(text);
  if (scp) {
    path = scp[1]!;
  } else {
    const fast = FAST_GITHUB_HTTPS_RE.exec(text);
    if (fast && !fast[1]!.includes("/.")) {
      path = fast[1]!;
    } else if (REMOTE_SCHEME_RE.test(text)) {
      try {
        const url = new URL(text);
        // A remote can carry a user (`ssh://git@github.com/...`) and a port;
        // the host is still the source of truth. Do not fold another forge into
        // a GitHub project merely because its path looks like owner/name.
        if (!GITHUB_HOST_RE.test(url.hostname)) return undefined;
        path = url.pathname;
      } catch {
        return undefined;
      }
    } else if (BARE_GITHUB_RE.test(text)) {
      path = text.slice(text.indexOf("/") + 1);
    } else {
      path = text;
    }
  }

  path = path.replace(EDGE_SLASH_RE, "").replace(DOT_GIT_RE, "");
  const slash = path.indexOf("/");
  if (slash <= 0 || path.indexOf("/", slash + 1) !== -1) return undefined;
  const owner = path.slice(0, slash);
  const repo = path.slice(slash + 1);
  // A name may start with `.`, `_` or `-` (`acme/.github`), as the native host accepts; `.` and `..` are paths.
  if (!isValidPart(owner) || !isValidPart(repo)) {
    return undefined;
  }
  return `${owner}/${repo}`;
}
