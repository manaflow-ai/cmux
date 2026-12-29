// The local web page a turn started or mentioned: a dev server's "Local: http://localhost:5173/",
// a prompt asking about http://127.0.0.1:3000/admin, an answer pointing at it. The chat header's
// preview opens the latest one. Only loopback hosts the pane's frame may load qualify (the page's
// CSP `frame-src` and URL+AgentPanePreview.swift name the same ones); 0.0.0.0, which a server binds
// but a browser does not reach, reads as localhost.
import type { AcpmuxRow } from "../model";
import { stripAnsi } from "./toolOutputModel";

// The host ends the name (`localhost.evil.com` is not loopback, a sentence's closing dot is fine);
// a colon after it must start a port.
const LOCAL_URL =
  /\bhttps?:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0)(?![\w-]|\.[\w-])(?::\d{1,5}(?!\d)|(?!:))(?:[/?#][^\s"'`<>()[\]{}]*)?/gi;

// An address given as a setting's value is a service the agent talks to, not a page to look at:
// `ANTHROPIC_BASE_URL=http://127.0.0.1:31415` (a model gateway, Leo 2026-10-19), `"baseUrl":
// "http://localhost:8080"`, `--api-url http://...`, `proxy: http://...`.
const SETTING_BEFORE = [
  // An environment variable: `ANTHROPIC_BASE_URL=`, `PORT_URL="` (upper case only).
  /\b[A-Z][A-Z0-9_]*=["']?$/,
  // A quoted key: `"baseUrl": "`, `'api_endpoint': `.
  /["'][\w-]*(?:url|uri|endpoint|proxy|base)["']\s*[:=]\s*["']?$/i,
  // An identifier ending in one: `baseUrl = `, `api_url: `, `upstreamProxy=`.
  /\b[a-z][\w]*?(?:Url|URL|Uri|URI|Endpoint|Proxy|_url|_uri|_endpoint|_proxy)\s*[:=]\s*["']?$/,
  // A YAML or INI key on its own line: `proxy: `, `url = `.
  /(?:^|\n)\s*(?:url|uri|base|endpoint|proxy)\s*[:=]\s*["']?$/,
  // A command-line flag: `--api-url `, `--proxy=`, `--endpoint "`.
  /(?:^|\s)--(?:[\w-]*-)?(?:url|uri|endpoint|proxy|api|base)(?:-[\w-]+)?[=\s]["']?$/,
];
// An API route answers a program, not a reader: `/v1/messages`, `/api/...`, `/graphql`, `/rpc`.
const API_PATH = /^\/(?:v\d+(?:\/|$)|api(?:\/|$)|graphql(?:\/|$)|rpc(?:\/|$)|healthz?(?:\/|$))/i;

/// The latest loopback page in `texts`, normalized (trailing punctuation dropped, 0.0.0.0 as
/// localhost), or nil. Settings' values and API routes are not pages (SETTING_BEFORE, API_PATH).
const TRAILING_URL_PUNCT = /[.,;:!?*_]+$/;
const LOOPBACK_HOST_HINT = /localhost|127\.0\.0\.1|0\.0\.0\.0/i;

export function latestLocalUrl(texts: readonly (string | undefined)[]): string | undefined {
  for (let i = texts.length - 1; i >= 0; i -= 1) {
    const text = texts[i];
    if (!text) continue;
    // Dev servers colour the address itself (`localhost:\x1b[1m5173`).
    const plain = stripAnsi(text);
    if (!plain.includes("://") || !LOOPBACK_HOST_HINT.test(plain)) continue;
    let found: string | undefined;
    LOCAL_URL.lastIndex = 0;
    for (let match = LOCAL_URL.exec(plain); match !== null; match = LOCAL_URL.exec(plain)) {
      const before = plain.slice(Math.max(0, match.index - 64), match.index);
      let isSetting = false;
      for (let s = 0; s < SETTING_BEFORE.length; s += 1) {
        if (SETTING_BEFORE[s]!.test(before)) {
          isSetting = true;
          break;
        }
      }
      if (isSetting) continue;
      const url = parsePageUrl(match[0].replace(TRAILING_URL_PUNCT, ""));
      if (url) found = url;
    }
    if (found) return found;
  }
  return undefined;
}

// Fast path for clean ASCII loopback dev-server URLs without allocating `new URL()`.
// Omits `%`, dot-segments, backslashes, and non-ASCII so WHATWG normalization falls back to `new URL()`.
const FAST_LOOPBACK_URL_RE =
  /^(https?):\/\/(localhost|127\.0\.0\.1|0\.0\.0\.0)(?::(\d{1,5}))?(?:(\/[A-Za-z0-9\-._~!$&'()*+,;=:@/]*)?(\?[A-Za-z0-9\-._~!$&'()*+,;=:@/?]*)?(#[A-Za-z0-9\-._~!$&'()*+,;=:@/?]*)?)?$/i;

function parsePageUrl(text: string): string | undefined {
  const fast = FAST_LOOPBACK_URL_RE.exec(text);
  if (fast) {
    const rawPath = fast[4] ?? "";
    if (!rawPath.includes("/.")) {
      const scheme = fast[1]!.toLowerCase();
      const rawHost = fast[2]!.toLowerCase();
      const host = rawHost === "0.0.0.0" ? "localhost" : rawHost;
      const portStr = fast[3];
      let portPart = "";
      if (portStr !== undefined) {
        const port = Number(portStr);
        if (port < 1 || port > 65_535) return undefined;
        const isDefault = (scheme === "http" && port === 80) || (scheme === "https" && port === 443);
        portPart = isDefault ? "" : `:${port}`;
      }
      const path = rawPath.length > 0 ? rawPath : "/";
      if (API_PATH.test(path)) return undefined;
      return `${scheme}://${host}${portPart}${path}${fast[5] ?? ""}${fast[6] ?? ""}`;
    }
  }
  try {
    const url = new URL(text);
    if (url.hostname === "0.0.0.0") url.hostname = "localhost";
    const port = url.port ? Number(url.port) : undefined;
    if (port !== undefined && (port < 1 || port > 65_535)) return undefined;
    return API_PATH.test(url.pathname) ? undefined : url.href;
  } catch {
    return undefined;
  }
}

/// The page a turn started or mentioned: its prompt, its answers, and its shell calls' commands
/// and output (where a dev server prints its address). Other tools' input and output (a file
/// read, a web fetch) are left out.
export function turnPreviewUrl(user: AcpmuxRow, turn: readonly AcpmuxRow[]): string | undefined {
  return turnServedUrl(turn) ?? textUrl(user, user.text);
}

/// The page the agent's side of a turn gave, never the person's prompt: an address the person
/// typed is not yet served (New project opens only what the agent serves, App.tsx).
export function turnServedUrl(turn: readonly AcpmuxRow[]): string | undefined {
  // The latest page is the last text's latest page that has one: each text is read once, so a live
  // turn's every new call reads only that call's text, not the turn's again (the header's Preview
  // reads the live turn on every record that adds a row or a call).
  for (let index = turn.length - 1; index >= 0; index -= 1) {
    const row = turn[index]!;
    const items = row.items ?? [];
    for (let at = items.length - 1; at >= 0; at -= 1) {
      const tool = items[at]!.tool;
      const url =
        tool?.kind === "execute" ? (textUrl(tool, tool.output) ?? textUrl(tool, tool.command, true)) : undefined;
      if (url) return url;
    }
    const url = row.kind === "assistant" ? textUrl(row, row.text) : undefined;
    if (url) return url;
  }
  return undefined;
}

/// `latestLocalUrl([text])`, kept with the object the text is from while that text is the same (a
/// call's command and output, a row's text): two texts per object at most, `second` the other one.
function textUrl(owner: object, text: string | undefined, second = false): string | undefined {
  if (!text) return undefined;
  const cache = second ? SECOND_URLS : TEXT_URLS;
  const known = cache.get(owner);
  if (known?.text === text) return known.url;
  const url = latestLocalUrl([text]);
  cache.set(owner, { text, url });
  return url;
}

const TEXT_URLS = new WeakMap<object, { text: string; url: string | undefined }>();
const SECOND_URLS = new WeakMap<object, { text: string; url: string | undefined }>();
