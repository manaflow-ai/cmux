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
const PAIRING_LINK_RE = /cmux-vnc:(\/\/)?pair/i;
const WS_U_RE = /\s/u;
const NON_SPACE_WS_U_RE = /[^\S ]/u;
const WRAP_BREAK_GLOBAL_RE = /[\n\r\t]/g;
const DELIM_U_RE = /[/?#]/u;
const SLASH_CMD_RE = /^\/[^/\s]+\s/u;
const NAMES_CMD_RE = /^\/([^/\s]+)(?:\s|$)/u;
const SCHEME_CANDIDATE_RE = /^\p{L}[\p{L}\p{N}+.-]*$/u;
const LEADING_DIGITS_RE = /^[0-9]*/;
const FILE_SCHEME_RE = /^file:\/\/\//i;
const ABOUT_SPLIT_RE = /[?#]/u;
const LEADING_SLASHES_RE = /^\/+/u;
const CHROMIUM_HOST_RE = /^[a-z0-9._-]+$/u;
const HOST_EXTRACT_RE = /^[^:]+:\/\/([^/?#]*)/;
const USERINFO_RE = /^[^@]*@/;
const PORT_TAIL_RE = /:[0-9]*$/;
const IPV6_NON_UNIQUE_RE = /^(fc|fd|fe[89ab])/;
const TLD_LETTERS_RE = /^\p{L}{2,}$/u;

export function containsPairingLink(text: string): boolean {
  return text.includes(":") && PAIRING_LINK_RE.test(text);
}

// The host owns link validation and navigation. Preserve the exact spelling and
// keep local links out of web search even when surrounded by other text.
const CMUX_LINK =
  /\b(?:cmux:(?!\/\/(?:mac-screen|stashed)(?:[/?#]|$))|cmux-(?:nightly|dev(?:-[a-z0-9.-]+)?):|https:\/\/(?:www\.)?cmux\.com(?::[0-9]*)?\/(?:[a-z]{2}(?:-[a-z]{2})?\/)?deeplink\/artifact(?:[/?#]|$))/i;

export function containsCmuxLink(text: string): boolean {
  return CMUX_LINK.test(text);
}

export function isCmuxLink(text: string): boolean {
  const query = text.trim();
  return query.search(CMUX_LINK) === 0 && !containsPairingLink(query);
}

export function classifyNewTabInput(input: string, options: NewTabIntentOptions = {}): NewTabIntent {
  const trimmed = input.trim();
  if (!trimmed) return { kind: "none" };
  if (containsPairingLink(trimmed)) return { kind: "refused", reason: "pairing_link" };
  if (trimmed.startsWith(TERMINAL_PREFIX)) return { kind: "terminal", command: trimmed.slice(1).trim() };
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
  if (WS_U_RE.test(text)) return encodingSpaces(text);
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
  const endAfterHost = text.slice(start).search(DELIM_U_RE);
  if (endAfterHost < 0) return undefined;
  const authorityEnd = start + endAfterHost;
  const firstSpace = text.search(WS_U_RE);
  if (firstSpace < 0 || authorityEnd >= firstSpace || NON_SPACE_WS_U_RE.test(text)) return undefined;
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
  for (let i = 0; i < text.length; i += 1) {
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
  return WS_U_RE.test(compacted) ? undefined : compacted;
}

/// `/resume <id>`, `/model opus`: a slash command with its arguments, whose first word has no
/// second `/`. Never a file (user 2026-11-20: New Tab offered `file:///resume%20<id>` on top); a
/// path with a space after a folder (`/Users/me/My Notes.txt`) still is one.
const isSlashCommandText = (text: string) => text.charCodeAt(0) === 47 && SLASH_CMD_RE.test(text);

/// `/emil-color`, `/cmux:cmux-chat`: a first word that names one of the agent's `commands`, alone too.
const namesCommand = (text: string, commands?: ReadonlySet<string>) => {
  if (!commands || commands.size === 0 || text.charCodeAt(0) !== 47) return false;
  const name = NAMES_CMD_RE.exec(text)?.[1];
  return name !== undefined && commands.has(name);
};

function fileURL(text: string, home?: string, commands?: ReadonlySet<string>): string | undefined {
  const c0 = text.charCodeAt(0);
  if (c0 === 47) {
    if (isSlashCommandText(text) || namesCommand(text, commands)) return undefined;
    return "file://" + encodePath(text);
  }
  if (c0 !== 126 || !home || (text.length > 1 && text.charCodeAt(1) !== 47)) return undefined;
  const base = home.endsWith("/") ? home : home + "/";
  return "file://" + encodePath(text.length === 1 ? base : base + text.slice(2));
}

const encodePath = (path: string) => path.split("/").map(encodeURIComponent).join("/");

function isAsciiDigits(text: string): boolean {
  const len = text.length;
  if (len === 0) return false;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

const isPort = (text: string) => isAsciiDigits(text) && Number(text) <= 65535;
const isOctet = (label: string) => isAsciiDigits(label) && Number(label) <= 255;

/// The scheme when the text starts with one. `localhost:3000` and `example.com:8080/x` are a
/// host and port, not a scheme.
function explicitScheme(text: string): string | undefined {
  const colon = text.indexOf(":");
  if (colon <= 0) return undefined;
  const candidate = text.slice(0, colon);
  if (!SCHEME_CANDIDATE_RE.test(candidate)) return undefined;
  const after = text.slice(colon + 1);
  const port = LEADING_DIGITS_RE.exec(after)![0];
  if (port && !after.startsWith("//")) {
    const rest = after.slice(port.length);
    if (!rest) return undefined;
    const rc = rest.charCodeAt(0);
    if (rc === 47 || rc === 63 || rc === 35) return undefined;
  }
  return candidate.toLowerCase();
}

function explicitURL(text: string, scheme: string): string | undefined {
  switch (scheme) {
    case "http":
    case "https":
      return hostOf(text) ? text : undefined;
    case "file":
      return FILE_SCHEME_RE.test(text) ? text : undefined;
    case "about":
      return text.toLowerCase() === "about:blank" ? "about:blank" : chromiumInternalURL(text, scheme);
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
  let rest = text.slice(text.indexOf(":") + 1);
  if (scheme === "about") {
    const page = rest.split(ABOUT_SPLIT_RE, 1)[0]!.toLowerCase();
    if (page === "blank" || page === "srcdoc") return undefined;
  }
  const canonicalScheme = scheme === "about" ? "chrome" : scheme;
  rest = rest.replace(LEADING_SLASHES_RE, "");
  const end = rest.search(DELIM_U_RE);
  const host = (end < 0 ? rest : rest.slice(0, end)).toLowerCase();
  if (!host || !CHROMIUM_HOST_RE.test(host)) return undefined;
  let tail = end < 0 ? "" : rest.slice(end);
  if (!tail.startsWith("/")) tail = "/" + tail;
  return `${canonicalScheme}://${host}${tail}`;
}

/// The host of `scheme://host...`, or "" when there is none.
function hostOf(text: string): string {
  const match = HOST_EXTRACT_RE.exec(text);
  if (!match) return "";
  const raw = match[1]!;
  const authority = raw.includes("@") ? raw.replace(USERINFO_RE, "") : raw;
  return authority.charCodeAt(0) === 91
    ? authority.slice(1, authority.indexOf("]"))
    : authority.includes(":")
      ? authority.replace(PORT_TAIL_RE, "")
      : authority;
}

function findAuthorityEnd(text: string): number {
  for (let i = 0; i < text.length; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35) return i;
  }
  return -1;
}

function schemeLessURL(text: string): string | undefined {
  const end = findAuthorityEnd(text);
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

/// Names and addresses that are not globally unique (BrowserURLResolver.isNonUniqueHost,
/// Chromium's `net::IsHostnameNonUnique`): private, shared and link-local IPv4, unique-local and
/// link-local IPv6, single-label hosts and the reserved or intranet suffixes.
function isNonUniqueHost(host: string): boolean {
  if (!host) return false;
  if (host.includes(":")) return IPV6_NON_UNIQUE_RE.test(host);
  if (!host.includes(".")) return !isAsciiDigits(host);
  const labels = host.split(".");
  if (labels.length === 4 && isOctet(labels[0]!) && isOctet(labels[1]!) && isOctet(labels[2]!) && isOctet(labels[3]!)) {
    const a = Number(labels[0]!);
    const b = Number(labels[1]!);
    return (
      a === 10 ||
      (a === 192 && b === 168) ||
      (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) ||
      (a === 100 && b >= 64 && b <= 127)
    );
  }
  for (let i = 0; i < labels.length; i += 1) {
    if (!labels[i]) return false;
  }
  if (INTRANET_SUFFIX_SET.has(host)) return true;
  for (let i = 0; i < INTRANET_DOT_SUFFIXES.length; i += 1) {
    if (host.endsWith(INTRANET_DOT_SUFFIXES[i]!)) return true;
  }
  return false;
}

/// Lowercased host (IPv6 brackets stripped) and whether a numeric port follows. A non-numeric
/// port gives an empty host.
function splitHostAndPort(authority: string): { host: string; hasPort: boolean } {
  const lower = authority.toLowerCase();
  if (lower.charCodeAt(0) === 91) {
    const close = lower.indexOf("]");
    if (close < 0) return { host: "", hasPort: false };
    const host = lower.slice(1, close);
    const rest = lower.slice(close + 1);
    if (!rest) return { host, hasPort: false };
    return rest.charCodeAt(0) === 58 && isPort(rest.slice(1)) ? { host, hasPort: true } : { host: "", hasPort: false };
  }
  const colon = lower.indexOf(":");
  if (colon < 0) return { host: lower, hasPort: false };
  return isPort(lower.slice(colon + 1)) ? { host: lower.slice(0, colon), hasPort: true } : { host: "", hasPort: false };
}

/// `localhost`, `*.localhost`, `127.0.0.0/8`, `::1` and `0.0.0.0`.
function isLoopback(host: string): boolean {
  if (host === "localhost" || host.endsWith(".localhost") || host === "::1" || host === "0.0.0.0") return true;
  if (!host.startsWith("127.")) return false;
  const octets = host.split(".");
  return octets.length === 4 && isOctet(octets[1]!) && isOctet(octets[2]!) && isOctet(octets[3]!);
}

/// Two or more labels whose last looks like a TLD (letters, or a numeric IPv4 address).
function isDottedHost(host: string): boolean {
  if (!host.includes(".")) return false;
  const labels = host.split(".");
  for (let i = 0; i < labels.length; i += 1) {
    if (!labels[i]) return false;
  }
  if (labels.length === 4 && isOctet(labels[0]!) && isOctet(labels[1]!) && isOctet(labels[2]!) && isOctet(labels[3]!))
    return true;
  const tld = labels[labels.length - 1]!;
  return tld.startsWith("xn--") || TLD_LETTERS_RE.test(tld);
}

/// `node.js`, `readme.md`: one token, no port, no path, no `www.`, ending in a file extension.
function looksLikeFileName(text: string): boolean {
  if (/[/?#:]/.test(text)) return false;
  const lower = text.toLowerCase();
  if (lower.startsWith("www.")) return false;
  const dot = lower.lastIndexOf(".");
  return dot > 0 && FILE_EXTENSIONS.has(lower.slice(dot + 1));
}
