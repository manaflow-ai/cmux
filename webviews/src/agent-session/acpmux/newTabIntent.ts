/// What the new tab field's text means (plans/cmux-next/new-tab.md section 3.1). Pure and
/// synchronous, so the page decides on every keystroke. The Swift `NewTabIntent` (CLI, MCP)
/// implements the same rules; `webviews/test/fixtures/new-tab-intents.json` is the table both
/// pass.

export type NewTabIntent =
  | { kind: "none" }
  /// `!` first: the tab becomes a terminal, `command` typed (not run) at its prompt.
  | { kind: "terminal"; command: string }
  /// An address the browser loads.
  | { kind: "url"; url: string }
  /// Plain text: a prompt for an agent (a web search is an explicit row, never a mode, R86).
  | { kind: "prompt"; text: string }
  /// Text nothing may load, search or send to an agent: an old Mac Screen pairing link
  /// (`pairing_link`; it carried a room secret). Return shows the host's refusal.
  | { kind: "refused"; reason: "pairing_link" };

export type NewTabIntentOptions = {
  /// The user's home folder, for `~` and `~/path`; without it those are text.
  home?: string;
  /// The agent's command and skill names, without the `/` (the names the field draws blue). A
  /// `/name` whose first word is one of them is a prompt, not a file at the disk's root (user
  /// 2026-11-26: a picked `/emil-ask-emil` offered `file:///emil-ask-emil` on top). The page alone
  /// knows them; the Swift `NewTabIntent` (CLI, MCP) has no agent list.
  commands?: ReadonlySet<string>;
};

/// The leading character that turns the tab into a terminal.
export const TERMINAL_PREFIX = "!";

/// File extensions that are also top-level domains or look like one. A bare `name.ext` with one
/// of these is text (Q4); a scheme, `www.`, a port or a path makes it an address.
const FILE_EXTENSIONS = new Set([
  "c",
  "cc",
  "cfg",
  "cjs",
  "conf",
  "cpp",
  "cs",
  "css",
  "csv",
  "dart",
  "env",
  "ex",
  "exs",
  "gif",
  "go",
  "gradle",
  "gz",
  "h",
  "hpp",
  "html",
  "ini",
  "java",
  "jpeg",
  "jpg",
  "js",
  "json",
  "jsx",
  "kt",
  "lock",
  "log",
  "lua",
  "md",
  "mdx",
  "mjs",
  "mts",
  "nix",
  "pdf",
  "php",
  "pl",
  "plist",
  "png",
  "py",
  "rb",
  "rs",
  "scss",
  "sh",
  "sql",
  "svelte",
  "svg",
  "swift",
  "tar",
  "toml",
  "ts",
  "tsx",
  "txt",
  "vue",
  "xml",
  "yaml",
  "yml",
  "zig",
  "zip",
  "zsh",
]);

/// Whether `text` holds an old Mac Screen pairing link (`cmux-vnc://pair?…` or
/// `cmux-vnc:pair?…`, any case, anywhere). The Swift `BrowserURLResolver.containsPairingLink`
/// is the same rule; the intent table holds both to it.
const WS_U_RE = /\s/u;
const NON_SPACE_WS_U_RE = /[^\S ]/u;
const WRAP_BREAK_GLOBAL_RE = /[\n\r\t]/g;
const SLASH_CMD_RE = /^\/[^/\s]+\s/u;
const NAMES_CMD_RE = /^\/([^/\s]+)(?:\s|$)/u;
const SCHEME_CANDIDATE_RE = /^\p{L}[\p{L}\p{N}+.-]*$/u;
const TLD_LETTERS_RE = /^\p{L}{2,}$/u;

function isAsciiWs(c: number): boolean {
  return c === 32 || (c >= 9 && c <= 13);
}

function hasWhitespace(text: string): boolean {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c <= 32) {
      if (isAsciiWs(c)) return true;
    } else if (c >= 128) {
      return WS_U_RE.test(text);
    }
  }
  return false;
}

export function containsPairingLink(text: string): boolean {
  const len = text.length;
  if (len < 13) return false;
  let colon = text.indexOf(":", 8);
  while (colon >= 8) {
    if (
      (text.charCodeAt(colon - 1) | 32) === 99 && // c
      (text.charCodeAt(colon - 2) | 32) === 110 && // n
      (text.charCodeAt(colon - 3) | 32) === 118 && // v
      text.charCodeAt(colon - 4) === 45 && // -
      (text.charCodeAt(colon - 5) | 32) === 120 && // x
      (text.charCodeAt(colon - 6) | 32) === 117 && // u
      (text.charCodeAt(colon - 7) | 32) === 109 && // m
      (text.charCodeAt(colon - 8) | 32) === 99 // c
    ) {
      let p = colon + 1;
      if (p + 1 < len && text.charCodeAt(p) === 47 && text.charCodeAt(p + 1) === 47) p += 2;
      if (
        p + 3 < len &&
        (text.charCodeAt(p) | 32) === 112 && // p
        (text.charCodeAt(p + 1) | 32) === 97 && // a
        (text.charCodeAt(p + 2) | 32) === 105 && // i
        (text.charCodeAt(p + 3) | 32) === 114 // r
      ) {
        return true;
      }
    }
    colon = text.indexOf(":", colon + 1);
  }
  return false;
}

export function classifyNewTabInput(input: string, options: NewTabIntentOptions = {}): NewTabIntent {
  const trimmed = input.trim();
  if (!trimmed) return { kind: "none" };
  if (containsPairingLink(trimmed)) return { kind: "refused", reason: "pairing_link" };
  if (trimmed.charCodeAt(0) === 33) return { kind: "terminal", command: trimmed.slice(1).trim() };
  const url = newTabURL(trimmed, options.home, options.commands);
  if (url) return { kind: "url", url };
  return { kind: "prompt", text: trimmed };
}

/// The address to load for `text`, or undefined for text. BrowserURLResolver's rules, plus
/// Chromium internal pages (`chrome://`, `chrome-extension://`, `about:` aliases) in canonical
/// form, which the app opens in a Chromium tab; then the file-name filter.
export function newTabURL(input: string, home?: string, commands?: ReadonlySet<string>): string | undefined {
  const trimmed = input.trim();
  if (!trimmed) return undefined;
  // Before the wrap breaks go: `/emil-color` on its own line is no part of `/emil-colornow`.
  if (namesCommand(trimmed, commands)) return undefined;
  const text = removingWrapBreaks(trimmed);
  if (text === undefined) return undefined;
  const file = fileURL(text, home, commands);
  if (file !== undefined) return file;
  if (hasWhitespace(text)) return encodingSpaces(text);
  const scheme = explicitScheme(text);
  if (scheme !== undefined) return explicitURL(text, scheme);
  if (looksLikeFileName(text)) return undefined;
  return schemeLessURL(text);
}

/// Like BrowserURLResolver.encodingSpaces: a pasted HTTP(S) or file URL may have literal
/// spaces in its path/query, but never in its authority. Only ASCII spaces are encoded;
/// other whitespace keeps the input as a prompt.
function encodingSpaces(text: string): string | undefined {
  const scheme = explicitScheme(text);
  if (scheme !== "http" && scheme !== "https" && scheme !== "file") return undefined;
  const delimiter = text.indexOf("://");
  if (delimiter < 0) return undefined;
  const start = delimiter + 3;
  const authorityEnd = findAuthorityEndFrom(text, start);
  if (authorityEnd < 0) return undefined;
  let firstSpace = -1;
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 32) {
      if (firstSpace < 0) firstSpace = i;
    } else if (c >= 9 && c <= 13) {
      return undefined;
    } else if (c >= 128) {
      if (NON_SPACE_WS_U_RE.test(text)) return undefined;
      break;
    }
  }
  if (firstSpace < 0 || authorityEnd >= firstSpace) return undefined;
  const encoded = text.replaceAll(" ", "%20");
  // The ordinary explicitURL check only extracts a nonempty host. This new path
  // must refuse malformed authorities/ports instead of turning bad pasted text
  // into an Open action (for example https://example.com:bad/path with space).
  if (scheme === "http" || scheme === "https") {
    try {
      const parsed = new URL(encoded);
      if (parsed.protocol !== `${scheme}:` || !parsed.hostname) return undefined;
    } catch {
      return undefined;
    }
  }
  return explicitURL(encoded, scheme);
}

/// The text with wrap breaks from a terminal paste removed when every break comes after the
/// host ended; unchanged without breaks; undefined when a break sits inside the host.
function removingWrapBreaks(text: string): string | undefined {
  let firstBreak = -1;
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 10 || c === 13 || c === 9) {
      firstBreak = i;
      break;
    }
  }
  if (firstBreak < 0) return text;
  const scheme = text.indexOf("://");
  const authorityStart = scheme < 0 ? 0 : scheme + 3;
  if (authorityStart > firstBreak) return undefined;
  let after = -1;
  for (let i = authorityStart; i < firstBreak; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35) {
      after = i;
      break;
    }
  }
  if (after < 0) return undefined;
  const compacted = text.replace(WRAP_BREAK_GLOBAL_RE, "");
  return hasWhitespace(compacted) ? undefined : compacted;
}

/// `/resume <id>`, `/model opus`: a slash command with its arguments, whose first word has no
/// second `/`. Never a file (user 2026-11-20: New Tab offered `file:///resume%20<id>` on top); a
/// path with a space after a folder (`/Users/me/My Notes.txt`) still is one.
function isSlashCommandText(text: string): boolean {
  if (text.charCodeAt(0) !== 47) return false;
  const len = text.length;
  for (let i = 1; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 47) return false;
    if (c <= 32) {
      if (isAsciiWs(c)) return i > 1;
    } else if (c >= 128) {
      return SLASH_CMD_RE.test(text);
    }
  }
  return false;
}

/// `/emil-color`, `/cmux:cmux-chat`: a first word that names one of the agent's `commands`, alone too.
function namesCommand(text: string, commands?: ReadonlySet<string>): boolean {
  if (!commands || commands.size === 0 || text.charCodeAt(0) !== 47) return false;
  const len = text.length;
  let end = len;
  for (let i = 1; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 47) return false;
    if (c <= 32) {
      if (isAsciiWs(c)) {
        end = i;
        break;
      }
    } else if (c >= 128) {
      const name = NAMES_CMD_RE.exec(text)?.[1];
      return name !== undefined && commands.has(name);
    }
  }
  return end > 1 && commands.has(text.slice(1, end));
}

function fileURL(text: string, home?: string, commands?: ReadonlySet<string>): string | undefined {
  const c0 = text.charCodeAt(0);
  if (c0 === 47) {
    if (isSlashCommandText(text) || namesCommand(text, commands)) return undefined;
    return "file://" + encodePath(text);
  }
  if (c0 !== 126 || !home || (text.length > 1 && text.charCodeAt(1) !== 47)) return undefined;
  const base = home.charCodeAt(home.length - 1) === 47 ? home : home + "/";
  return "file://" + encodePath(text.length === 1 ? base : base + text.slice(2));
}

function isUnencodedPathChar(c: number): boolean {
  return (
    (c >= 97 && c <= 122) || // a-z
    (c >= 65 && c <= 90) || // A-Z
    (c >= 48 && c <= 57) || // 0-9
    c === 47 || // /
    c === 45 || // -
    c === 95 || // _
    c === 46 || // .
    c === 33 || // !
    c === 126 || // ~
    c === 42 || // *
    c === 39 || // '
    c === 40 || // (
    c === 41 // )
  );
}

function encodePath(path: string): string {
  const len = path.length;
  let needsEncode = false;
  for (let i = 0; i < len; i += 1) {
    if (!isUnencodedPathChar(path.charCodeAt(i))) {
      needsEncode = true;
      break;
    }
  }
  if (!needsEncode) return path;
  let out = "";
  let start = 0;
  while (true) {
    const slash = path.indexOf("/", start);
    const end = slash < 0 ? len : slash;
    out += encodeURIComponent(path.slice(start, end));
    if (slash < 0) return out;
    out += "/";
    start = slash + 1;
  }
}

function isAsciiDigitsRange(text: string, start: number, end: number): boolean {
  if (start >= end) return false;
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

function isPortRange(text: string, start: number, end: number): boolean {
  if (start >= end) return false;
  let value = 0;
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) return false;
    value = value * 10 + (c - 48);
    if (value > 65535) return false;
  }
  return true;
}

/// Parses an IPv4 dotted-quad (`a.b.c.d`, each 0..255) without allocating an array.
/// Returns `(a << 8) | b` on success, or -1 if `host` is not a valid 4-octet IPv4 string.
function parseIpv4(host: string): number {
  const len = host.length;
  let i = 0;
  let a = 0;
  let b = 0;
  for (let part = 0; part < 4; part += 1) {
    if (i >= len) return -1;
    const start = i;
    let val = 0;
    while (i < len) {
      const c = host.charCodeAt(i);
      if (c === 46) break;
      if (c < 48 || c > 57) return -1;
      val = val * 10 + (c - 48);
      if (val > 255) return -1;
      i += 1;
    }
    if (i === start) return -1;
    if (part === 0) a = val;
    else if (part === 1) b = val;
    if (part < 3) {
      if (i >= len || host.charCodeAt(i) !== 46) return -1;
      i += 1;
    }
  }
  return i === len ? (a << 8) | b : -1;
}

/// The scheme when the text starts with one. `localhost:3000` and `example.com:8080/x` are a
/// host and port, not a scheme.
function explicitScheme(text: string): string | undefined {
  const colon = text.indexOf(":");
  if (colon <= 0) return undefined;
  let hasUpper = false;
  let hasNonAscii = false;
  const c0 = text.charCodeAt(0);
  if (c0 >= 128) {
    hasNonAscii = true;
  } else if (c0 >= 65 && c0 <= 90) {
    hasUpper = true;
  } else if (c0 < 97 || c0 > 122) {
    return undefined;
  }
  if (!hasNonAscii) {
    for (let i = 1; i < colon; i += 1) {
      const c = text.charCodeAt(i);
      if (c >= 97 && c <= 122) continue;
      if (c >= 65 && c <= 90) {
        hasUpper = true;
        continue;
      }
      if ((c >= 48 && c <= 57) || c === 43 || c === 45 || c === 46) continue;
      if (c >= 128) {
        hasNonAscii = true;
        break;
      }
      return undefined;
    }
  }
  const candidate = text.slice(0, colon);
  if (hasNonAscii && !SCHEME_CANDIDATE_RE.test(candidate)) return undefined;
  const afterStart = colon + 1;
  const len = text.length;
  const isDoubleSlash =
    afterStart + 1 < len && text.charCodeAt(afterStart) === 47 && text.charCodeAt(afterStart + 1) === 47;
  if (!isDoubleSlash) {
    let p = afterStart;
    while (p < len) {
      const c = text.charCodeAt(p);
      if (c < 48 || c > 57) break;
      p += 1;
    }
    if (p > afterStart) {
      if (p === len) return undefined;
      const rc = text.charCodeAt(p);
      if (rc === 47 || rc === 63 || rc === 35) return undefined;
    }
  }
  return hasUpper || hasNonAscii ? candidate.toLowerCase() : candidate;
}

function explicitURL(text: string, scheme: string): string | undefined {
  switch (scheme) {
    case "http":
    case "https":
      return hostOf(text) ? text : undefined;
    case "file":
      return text.length >= 8 &&
        (text.charCodeAt(0) | 32) === 102 &&
        (text.charCodeAt(1) | 32) === 105 &&
        (text.charCodeAt(2) | 32) === 108 &&
        (text.charCodeAt(3) | 32) === 101 &&
        text.charCodeAt(4) === 58 &&
        text.charCodeAt(5) === 47 &&
        text.charCodeAt(6) === 47 &&
        text.charCodeAt(7) === 47
        ? text
        : undefined;
    case "about":
      return text.length === 11 && text.toLowerCase() === "about:blank"
        ? "about:blank"
        : chromiumInternalURL(text, scheme);
    case "chrome":
    case "chrome-extension":
      return chromiumInternalURL(text, scheme);
    default:
      return undefined;
  }
}

/// A Chromium internal page in Chromium's canonical form (ChromiumInternalURL.swift, the same
/// rule): lowercase scheme and host, optional slashes after the colon, an empty path is `/`,
/// and `about:<page>` is `chrome://<page>` (not about:blank or about:srcdoc). Userinfo, a port
/// or other host characters than letters, digits, `-`, `_` and `.` are not a page. The app
/// opens these in a Chromium tab.
function chromiumInternalURL(text: string, scheme: string): string | undefined {
  const len = text.length;
  let pos = text.indexOf(":") + 1;
  if (scheme === "about") {
    let pageEnd = pos;
    while (pageEnd < len) {
      const c = text.charCodeAt(pageEnd);
      if (c === 63 || c === 35) break;
      pageEnd += 1;
    }
    const pageLen = pageEnd - pos;
    if (pageLen === 5 || pageLen === 6) {
      const page = text.slice(pos, pageEnd).toLowerCase();
      if (page === "blank" || page === "srcdoc") return undefined;
    }
  }
  const canonicalScheme = scheme === "about" ? "chrome" : scheme;
  while (pos < len && text.charCodeAt(pos) === 47) pos += 1;
  const end = findAuthorityEndFrom(text, pos);
  const hostEnd = end < 0 ? len : end;
  if (hostEnd <= pos) return undefined;
  let hasUpper = false;
  for (let i = pos; i < hostEnd; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 97 && c <= 122) continue;
    if (c >= 65 && c <= 90) {
      hasUpper = true;
      continue;
    }
    if ((c >= 48 && c <= 57) || c === 46 || c === 95 || c === 45) continue;
    return undefined;
  }
  const rawHost = text.slice(pos, hostEnd);
  const host = hasUpper ? rawHost.toLowerCase() : rawHost;
  if (end < 0) return `${canonicalScheme}://${host}/`;
  return text.charCodeAt(end) === 47
    ? `${canonicalScheme}://${host}${text.slice(end)}`
    : `${canonicalScheme}://${host}/${text.slice(end)}`;
}

/// The host of `scheme://host...`, or "" when there is none.
function hostOf(text: string): string {
  const sep = text.indexOf("://");
  if (sep <= 0) return "";
  const firstColon = text.indexOf(":");
  if (firstColon !== sep) return "";
  const rawStart = sep + 3;
  const len = text.length;
  let rawEnd = rawStart;
  while (rawEnd < len) {
    const c = text.charCodeAt(rawEnd);
    if (c === 47 || c === 63 || c === 35) break;
    rawEnd += 1;
  }
  let authStart = rawStart;
  const at = text.indexOf("@", rawStart);
  if (at >= 0 && at < rawEnd) authStart = at + 1;
  if (authStart >= rawEnd) return "";
  if (text.charCodeAt(authStart) === 91) {
    const close = text.indexOf("]", authStart);
    if (close >= 0 && close < rawEnd) return text.slice(authStart + 1, close);
    return authStart + 1 < rawEnd - 1 ? text.slice(authStart + 1, rawEnd - 1) : "";
  }
  let p = rawEnd;
  while (p > authStart) {
    const c = text.charCodeAt(p - 1);
    if (c < 48 || c > 57) break;
    p -= 1;
  }
  if (p > authStart && text.charCodeAt(p - 1) === 58) rawEnd = p - 1;
  return text.slice(authStart, rawEnd);
}

function findAuthorityEndFrom(text: string, from: number): number {
  const len = text.length;
  for (let i = from; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35) return i;
  }
  return -1;
}

function schemeLessURL(text: string): string | undefined {
  const end = findAuthorityEndFrom(text, 0);
  const authority = end < 0 ? text : text.slice(0, end);
  if (!authority || authority.includes("@")) return undefined;
  const { host, hasPort } = splitHostAndPort(authority);
  if (!host) return undefined;
  if (isLoopback(host)) return "http://" + text;
  if (isNonUniqueHost(host)) {
    // Chromium never upgrades private IPs or intranet names to https (no certificate). A single
    // label needs a port or a path (`go/gday`, `devbox:8080`, `router/`); alone it is text.
    const hasPath = text.charCodeAt(authority.length) === 47;
    if (!host.includes(".") && !host.includes(":") && !hasPort && !hasPath) return undefined;
    return "http://" + text;
  }
  if (hasPort || isDottedHost(host)) return "https://" + text;
  return undefined;
}

const INTRANET_SUFFIXES = [
  "local",
  "lan",
  "internal",
  "intranet",
  "corp",
  "home",
  "localdomain",
  "test",
  "example",
  "invalid",
  "home.arpa",
];
const INTRANET_SUFFIX_SET = new Set(INTRANET_SUFFIXES);
const INTRANET_DOT_SUFFIXES = INTRANET_SUFFIXES.map((s) => `.${s}`);

function hasEmptyDotLabel(host: string): boolean {
  const len = host.length;
  return host.charCodeAt(0) === 46 || host.charCodeAt(len - 1) === 46 || host.includes("..");
}

/// Names and addresses that are not globally unique (BrowserURLResolver.isNonUniqueHost,
/// Chromium's `net::IsHostnameNonUnique`): private, shared and link-local IPv4, unique-local and
/// link-local IPv6, single-label hosts and the reserved or intranet suffixes.
function isNonUniqueHost(host: string): boolean {
  if (!host) return false;
  if (host.includes(":")) {
    if (host.length < 2 || host.charCodeAt(0) !== 102) return false;
    const c1 = host.charCodeAt(1);
    if (c1 === 99 || c1 === 100) return true; // fc, fd
    if (c1 === 101 && host.length >= 3) {
      const c2 = host.charCodeAt(2);
      return c2 === 56 || c2 === 57 || c2 === 97 || c2 === 98; // fe8, fe9, fea, feb
    }
    return false;
  }
  if (!host.includes(".")) return !isAsciiDigitsRange(host, 0, host.length);
  const ipv4 = parseIpv4(host);
  if (ipv4 >= 0) {
    const a = ipv4 >> 8;
    const b = ipv4 & 0xff;
    return (
      a === 10 ||
      (a === 192 && b === 168) ||
      (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) ||
      (a === 100 && b >= 64 && b <= 127)
    );
  }
  if (hasEmptyDotLabel(host)) return false;
  if (INTRANET_SUFFIX_SET.has(host)) return true;
  for (let i = 0; i < INTRANET_DOT_SUFFIXES.length; i += 1) {
    if (host.endsWith(INTRANET_DOT_SUFFIXES[i]!)) return true;
  }
  return false;
}

function toLowerIfNeeded(text: string): string {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if ((c >= 65 && c <= 90) || c >= 128) return text.toLowerCase();
  }
  return text;
}

/// Lowercased host (IPv6 brackets stripped) and whether a numeric port follows. A non-numeric
/// port gives an empty host.
function splitHostAndPort(authority: string): { host: string; hasPort: boolean } {
  const lower = toLowerIfNeeded(authority);
  const len = lower.length;
  if (lower.charCodeAt(0) === 91) {
    const close = lower.indexOf("]");
    if (close < 0) return { host: "", hasPort: false };
    const host = lower.slice(1, close);
    if (close + 1 === len) return { host, hasPort: false };
    return lower.charCodeAt(close + 1) === 58 && isPortRange(lower, close + 2, len)
      ? { host, hasPort: true }
      : { host: "", hasPort: false };
  }
  const colon = lower.indexOf(":");
  if (colon < 0) return { host: lower, hasPort: false };
  return isPortRange(lower, colon + 1, len)
    ? { host: lower.slice(0, colon), hasPort: true }
    : { host: "", hasPort: false };
}

/// `localhost`, `*.localhost`, `127.0.0.0/8`, `::1` and `0.0.0.0`.
function isLoopback(host: string): boolean {
  if (host === "localhost" || host.endsWith(".localhost") || host === "::1" || host === "0.0.0.0") return true;
  if (!host.startsWith("127.")) return false;
  return parseIpv4(host) >= 0;
}

/// Two or more labels whose last looks like a TLD (letters, or a numeric IPv4 address).
function isDottedHost(host: string): boolean {
  const lastDot = host.lastIndexOf(".");
  if (lastDot < 0) return false;
  if (hasEmptyDotLabel(host)) return false;
  if (parseIpv4(host) >= 0) return true;
  const tldStart = lastDot + 1;
  const len = host.length;
  const tldLen = len - tldStart;
  if (tldLen >= 4 && host.startsWith("xn--", tldStart)) return true;
  if (tldLen < 2) return false;
  for (let i = tldStart; i < len; i += 1) {
    const c = host.charCodeAt(i);
    if (c >= 97 && c <= 122) continue;
    if (c >= 128) return TLD_LETTERS_RE.test(host.slice(tldStart));
    return false;
  }
  return true;
}

/// `node.js`, `readme.md`: one token, no port, no path, no `www.`, ending in a file extension.
function looksLikeFileName(text: string): boolean {
  const len = text.length;
  let lastDot = -1;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35 || c === 58) return false;
    if (c === 46) lastDot = i;
  }
  if (lastDot <= 0) return false;
  if (
    len >= 4 &&
    (text.charCodeAt(0) | 32) === 119 &&
    (text.charCodeAt(1) | 32) === 119 &&
    (text.charCodeAt(2) | 32) === 119 &&
    text.charCodeAt(3) === 46
  ) {
    return false;
  }
  const extStart = lastDot + 1;
  let hasUpper = false;
  for (let i = extStart; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 65 && c <= 90) {
      hasUpper = true;
    } else if (c >= 128) {
      hasUpper = true;
      break;
    }
  }
  const ext = text.slice(extStart);
  return FILE_EXTENSIONS.has(hasUpper ? ext.toLowerCase() : ext);
}
