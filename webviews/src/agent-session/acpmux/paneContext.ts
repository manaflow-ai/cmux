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

// Punycode-safe pre-filter: skips `new URL()` for clean ASCII external hosts that cannot be
// a local dev server or github.com. Falls back to `new URL()` on IPv4/IPv6, punycode, escapes, or userinfo.
function mightBeWorkingUrl(raw: string): boolean {
  const protoEnd = raw.indexOf("://");
  if (protoEnd < 0) return false;
  const hostStart = protoEnd + 3;
  if (hostStart >= raw.length) return false;
  const c0 = raw.charCodeAt(hostStart);
  // IPv6 bracket, numeric IPv4/shorthand, or non-ASCII: defer to WHATWG URL.
  if (c0 === 91 || (c0 >= 48 && c0 <= 57) || c0 > 127) return true;
  let hostEnd = -1;
  let hasDot = false;
  let i = hostStart;
  while (i < raw.length) {
    const c = raw.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35) break;
    if (c <= 32 || c > 127 || c === 64 || c === 92 || c === 37) return true;
    if (c === 58) {
      if (hostEnd === -1) hostEnd = i;
    } else if (hostEnd === -1 && c === 46) {
      hasDot = true;
    }
    i += 1;
  }
  if (hostEnd === -1) hostEnd = i;
  if (!hasDot) return true;
  const host = raw.slice(hostStart, hostEnd).toLowerCase();
  if (host.startsWith("xn--") || host.includes(".xn--")) return true;
  return host === "github.com" || host === "www.github.com" || host.endsWith(".localhost");
}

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
      const candidate = matches[m]!;
      if (!mightBeWorkingUrl(candidate)) continue;
      let url: URL;
      try {
        url = new URL(candidate.replace(TRAILING_PUNCT_RE, ""));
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
  let cwd: string | undefined;
  const sessions = snapshot.sessions;
  for (let i = 0; i < sessions.length; i += 1) {
    if (sessions[i]!.sessionId === snapshot.sessionId) {
      cwd = sessions[i]!.cwd;
      break;
    }
  }
  const urls = workingURLs(snapshot.rows);
  return cwd ? { cwd, urls } : { urls };
}
