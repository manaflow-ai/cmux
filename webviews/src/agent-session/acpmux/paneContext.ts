import type { AcpmuxRow, AcpmuxSnapshot } from "./model";

/** What the agent is working on, for a terminal or browser tab opened from its chat (#16620). */
export type PaneContext = { cwd?: string; urls: string[] };

const URL_PATTERN = /\bhttps?:\/\/[^\s<>"'`()[\]{}]+/g;
const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "0.0.0.0", "[::1]"]);

/** A local dev server. `0.0.0.0` (a bind address) becomes `localhost`, which a browser can open. */
function devServer(url: URL): URL | undefined {
  const host = url.hostname.toLowerCase();
  if (!LOCAL_HOSTS.has(host) && !host.endsWith(".localhost")) return undefined;
  if (host === "0.0.0.0") url.hostname = "localhost";
  return url;
}

const GITHUB_HOST_RE = /^(?:www\.)?github\.com$/i;
const GITHUB_PR_PATH_RE = /^\/[^/]+\/[^/]+\/pull\/\d+/;
const TRAILING_PUNCT_RE = /[.,;:!?]+$/;

const isPullRequest = (url: URL) => GITHUB_HOST_RE.test(url.hostname) && GITHUB_PR_PATH_RE.test(url.pathname);

/**
 * The transcript's dev servers, then its pull request links, each newest first, at most
 * `limit`. Other URLs are left out: a browser tab opened from the chat loads one of these
 * or nothing. Trailing sentence punctuation is not part of a URL.
 */
export function workingURLs(rows: AcpmuxRow[], limit = 20): string[] {
  if (limit <= 0) return [];
  const devServers: string[] = [];
  const pullRequests: string[] = [];
  const seen = new Set<string>();

  const scan = (text: string | undefined): boolean => {
    if (!text || (!text.includes("http://") && !text.includes("https://"))) return false;
    const matches = text.match(URL_PATTERN);
    if (!matches) return false;
    for (let m = matches.length - 1; m >= 0; m -= 1) {
      let url: URL;
      try {
        url = new URL(matches[m]!.replace(TRAILING_PUNCT_RE, ""));
      } catch {
        continue;
      }
      const isDev = Boolean(devServer(url));
      if (!isDev && !isPullRequest(url)) continue;
      const href = url.toString();
      if (seen.has(href)) continue;
      seen.add(href);
      if (isDev) {
        devServers.push(href);
        if (devServers.length >= limit) return true;
      } else if (pullRequests.length < limit) {
        pullRequests.push(href);
      }
    }
    return false;
  };

  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    const items = row.items;
    if (items) {
      for (let i = items.length - 1; i >= 0; i -= 1) {
        const item = items[i]!;
        if (scan(item.tool?.output)) return devServers;
        if (scan(item.tool?.inputSummary)) return devServers;
        if (scan(item.text)) return devServers;
      }
    }
    if (scan(row.text)) return devServers;
  }
  // Ranked over the whole transcript, so 20 newer doc links never hide the dev server.
  const remaining = limit - devServers.length;
  for (let i = 0; i < pullRequests.length && i < remaining; i += 1) devServers.push(pullRequests[i]!);
  return devServers;
}

/** The selected session's cwd and the transcript's working URLs. */
export function paneContext(snapshot: Pick<AcpmuxSnapshot, "rows" | "sessions" | "sessionId">): PaneContext {
  const cwd = snapshot.sessions.find((session) => session.sessionId === snapshot.sessionId)?.cwd;
  const urls = workingURLs(snapshot.rows);
  return cwd ? { cwd, urls } : { urls };
}
