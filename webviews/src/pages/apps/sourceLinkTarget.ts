import type { AppGitSource } from "./types";

const TREE_PATH: Record<string, string> = {
  "github.com": "/tree/",
  "codeberg.org": "/tree/",
  "gitlab.com": "/-/tree/",
};

const COMMIT_HEX_RE = /^[0-9a-f]{7,64}$/i;
const TRAILING_SLASH_RE = /\/+$/;
const DOT_GIT_RE = /\.git$/;
const EDGE_SLASH_RE = /^\/+|\/+$/g;
// Punycode-safe fast path for clean ASCII https host[:port] without allocating `new URL()`.
// Omits non-standard port 443 and non-ASCII/punycode/userinfo/backslashes so WHATWG URL handles edge cases.
const FAST_HTTPS_HOST_RE =
  /^https:\/\/((?:(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?::([1-9]\d{0,4}))?)(?:\/[A-Za-z0-9\-._~!*+,;=:@/]*)?$/i;

function fastHttpsHost(base: string): string | undefined {
  const fast = FAST_HTTPS_HOST_RE.exec(base);
  if (!fast) return undefined;
  const portStr = fast[2];
  if (portStr !== undefined) {
    const port = Number(portStr);
    if (port > 65_535 || port === 443) return undefined;
  }
  return fast[1]!.toLowerCase();
}

/** The pinned link's text and href, or undefined when the app has no https repo and commit. */
export function sourceLink(source: AppGitSource): { text: string; href: string } | undefined {
  const { repository, commit } = source;
  if (!repository?.startsWith("https://") || !commit || !COMMIT_HEX_RE.test(commit)) return undefined;
  const base = repository.replace(TRAILING_SLASH_RE, "").replace(DOT_GIT_RE, "");
  let host = fastHttpsHost(base);
  if (host === undefined) {
    try {
      host = new URL(base).host.toLowerCase();
    } catch {
      return undefined;
    }
  }
  const path = source.path?.replace(EDGE_SLASH_RE, "") ?? "";
  const shown = base.slice("https://".length) + (path ? `/${path}` : "");
  const tree = TREE_PATH[host];
  let href = base;
  if (tree) {
    let hrefPath = "";
    if (path) {
      let pos = 0;
      while (pos <= path.length) {
        const slash = path.indexOf("/", pos);
        const end = slash === -1 ? path.length : slash;
        hrefPath += `/${encodeURIComponent(path.slice(pos, end))}`;
        if (slash === -1) break;
        pos = slash + 1;
      }
    }
    href = `${base}${tree}${commit}${hrefPath}`;
  }
  return { text: `${shown} @ ${commit.slice(0, 7)}`, href };
}
