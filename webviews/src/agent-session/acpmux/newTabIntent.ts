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
export function containsPairingLink(text: string): boolean {
  return /cmux-vnc:(\/\/)?pair/i.test(text);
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
  // `~/.local/bin/yab help me get rid of all but the first space`: a sentence after an address is a
  // prompt, never one long `file:///…yab%20help%20me…` (user 2026-12-04). `leadingAddress` offers the
  // address itself under Ask.
  if (proseAfterAddress(text)) return undefined;
  const file = fileURL(text, home, commands);
  if (file !== undefined) return file;
  if (/\s/u.test(text)) return encodingSpaces(text);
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
  const endAfterHost = text.slice(start).search(/[/?#]/u);
  if (endAfterHost < 0) return undefined;
  const authorityEnd = start + endAfterHost;
  const firstSpace = text.search(/\s/u);
  if (firstSpace < 0 || authorityEnd >= firstSpace || /[^\S ]/u.test(text)) return undefined;
  const encoded = text.replace(/ /g, "%20");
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
  const firstBreak = text.search(/[\n\r\t]/);
  if (firstBreak < 0) return text;
  const scheme = text.indexOf("://");
  const authorityStart = scheme < 0 ? 0 : scheme + 3;
  if (authorityStart > firstBreak) return undefined;
  const after = text.slice(authorityStart).search(/[/?#]/);
  if (after < 0 || authorityStart + after >= firstBreak) return undefined;
  const compacted = text.replace(/[\n\r\t]/g, "");
  return /\s/u.test(compacted) ? undefined : compacted;
}

/// Words a sentence has and a file or folder name almost never does. A spaced name that holds one
/// ("help me fix", "look at the build") is prose. The Swift `NewTabIntent.proseWords` is the same list.
const PROSE_WORDS = new Set([
  "a", "all", "an", "and", "are", "but", "can", "could", "do", "does", "fix", "for", "from", "get",
  "help", "how", "i", "if", "is", "it", "me", "my", "not", "of", "or", "please", "should", "so",
  "the", "this", "to", "we", "what", "when", "why", "with", "would", "you", "your",
]); // prettier-ignore

/// The part of `text` where a typed space is a file name's or a sentence's, or undefined when the
/// text is no path or address with a space there: all of a path (`/x`, `~/x`), an `http(s)` or
/// `file` URL's path (a space in its query or fragment is the query's: `?q=a b`).
function spacedPath(text: string): string | undefined {
  if (text.startsWith("/") || text.startsWith("~/")) return text;
  const scheme = explicitScheme(text);
  if (scheme !== "http" && scheme !== "https" && scheme !== "file") return undefined;
  const delimiter = text.indexOf("://");
  if (delimiter < 0) return undefined;
  const start = delimiter + 3;
  const pathAt = text.slice(start).search(/[/?#]/u);
  if (pathAt < 0 || text[start + pathAt] !== "/") return undefined;
  const path = text.slice(start + pathAt);
  const queryAt = path.search(/[?#]/u);
  return queryAt < 0 ? path : path.slice(0, queryAt);
}

/// Whether `text` is an address (a path, an `http(s)` or `file` URL) with a sentence after it:
/// `~/.local/bin/yab help me get rid of all but the first space`, `https://github.com/a/b fix this`.
/// Its first space starts the sentence unless what follows reads as more of a name: one word
/// (`https://example.com/a path`), a later folder (`~/My Folder/x`), words that each start with a
/// capital or digit (`Application Support`), or a file name with an extension and no sentence word
/// (`CleanShot 2026-12-04 at 10.03.01 PM.mp4`). A
/// flag (`--help`), a shell operator (`|`, `>`) or a sentence word (`fix the build`) after the space is
/// never a name.
export function proseAfterAddress(text: string): boolean {
  const path = spacedPath(text);
  if (path === undefined) return false;
  const space = path.search(/\s/u);
  if (space < 0) return false;
  const words = path.slice(space).trim().split(/\s+/u).filter(Boolean);
  if (!words.length) return false;
  if (words.some((word) => /^(?:-{1,2}[\p{L}\p{N}]|[|&<>;]{1,2}$)/u.test(word))) return true;
  if (words.some((word) => PROSE_WORDS.has(word.toLowerCase().replace(/[.,!?:;]+$/u, "")))) return true;
  if (words.length === 1 || words.some((word) => word.includes("/"))) return false;
  if (words.every((word) => !/^\p{Ll}/u.test(word))) return false;
  return !/\.[\p{N}]*\p{L}[\p{L}\p{N}]{0,7}$/u.test(words[words.length - 1]!);
}

/// The address a sentence starts with, offered under Ask (`~/.local/bin/yab help me …` offers
/// `~/.local/bin/yab`): the first word of text that is a prompt, when that word alone is an address.
/// A `/word` with no second `/` is a slash command, never a folder under `/`.
export function leadingAddress(
  input: string,
  options: NewTabIntentOptions = {},
): { url: string; text: string } | undefined {
  const trimmed = input.trim();
  const space = trimmed.search(/\s/u);
  if (space <= 0 || /[\n\r]/u.test(trimmed)) return undefined;
  const word = trimmed.slice(0, space);
  if (word.startsWith("/") && !word.slice(1).includes("/")) return undefined;
  if (classifyNewTabInput(trimmed, options).kind !== "prompt") return undefined;
  const intent = classifyNewTabInput(word, options);
  return intent.kind === "url" ? { url: intent.url, text: word } : undefined;
}

/// `/resume <id>`, `/model opus`: a slash command with its arguments, whose first word has no
/// second `/`. Never a file (user 2026-11-20: New Tab offered `file:///resume%20<id>` on top); a
/// path with a space after a folder (`/Users/me/My Notes.txt`) still is one.
const isSlashCommandText = (text: string) => /^\/[^/\s]+\s/u.test(text);

/// `/emil-color`, `/cmux:cmux-chat`: a first word that names one of the agent's `commands`, alone too.
const namesCommand = (text: string, commands?: ReadonlySet<string>) => {
  const name = /^\/([^/\s]+)(?:\s|$)/u.exec(text)?.[1];
  return name !== undefined && !!commands?.has(name);
};

function fileURL(text: string, home?: string, commands?: ReadonlySet<string>): string | undefined {
  if (isSlashCommandText(text) || namesCommand(text, commands)) return undefined;
  if (text.startsWith("/")) return "file://" + encodePath(text);
  if (!home || (text !== "~" && !text.startsWith("~/"))) return undefined;
  const base = home.endsWith("/") ? home : home + "/";
  return "file://" + encodePath(text === "~" ? base : base + text.slice(2));
}

const encodePath = (path: string) => path.split("/").map(encodeURIComponent).join("/");

const isPort = (text: string) => /^[0-9]+$/.test(text) && Number(text) <= 65535;

/// The scheme when the text starts with one. `localhost:3000` and `example.com:8080/x` are a
/// host and port, not a scheme.
function explicitScheme(text: string): string | undefined {
  const colon = text.indexOf(":");
  if (colon < 0) return undefined;
  const candidate = text.slice(0, colon);
  if (!/^\p{L}[\p{L}\p{N}+.-]*$/u.test(candidate)) return undefined;
  const after = text.slice(colon + 1);
  const port = /^[0-9]*/.exec(after)![0];
  if (port && !after.startsWith("//")) {
    const rest = after.slice(port.length);
    if (!rest || "/?#".includes(rest[0]!)) return undefined;
  }
  return candidate.toLowerCase();
}

function explicitURL(text: string, scheme: string): string | undefined {
  switch (scheme) {
    case "http":
    case "https":
      return hostOf(text) ? text : undefined;
    case "file":
      return /^file:\/\/\//i.test(text) ? text : undefined;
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
    const page = rest.split(/[?#]/u, 1)[0]!.toLowerCase();
    if (page === "blank" || page === "srcdoc") return undefined;
  }
  const canonicalScheme = scheme === "about" ? "chrome" : scheme;
  rest = rest.replace(/^\/+/u, "");
  const end = rest.search(/[/?#]/u);
  const host = (end < 0 ? rest : rest.slice(0, end)).toLowerCase();
  if (!host || !/^[a-z0-9._-]+$/u.test(host)) return undefined;
  let tail = end < 0 ? "" : rest.slice(end);
  if (!tail.startsWith("/")) tail = "/" + tail;
  return `${canonicalScheme}://${host}${tail}`;
}

/// The host of `scheme://host...`, or "" when there is none.
function hostOf(text: string): string {
  const match = /^[^:]+:\/\/([^/?#]*)/.exec(text);
  if (!match) return "";
  const authority = match[1]!.replace(/^[^@]*@/, "");
  return authority.startsWith("[") ? authority.slice(1, authority.indexOf("]")) : authority.replace(/:[0-9]*$/, "");
}

function schemeLessURL(text: string): string | undefined {
  const end = text.search(/[/?#]/);
  const authority = end < 0 ? text : text.slice(0, end);
  if (!authority || authority.includes("@")) return undefined;
  const { host, hasPort } = splitHostAndPort(authority);
  if (!host) return undefined;
  if (isLoopback(host)) return "http://" + text;
  if (isNonUniqueHost(host)) {
    // Chromium never upgrades private IPs or intranet names to https (no certificate). A single
    // label needs a port or a path (`go/gday`, `devbox:8080`, `router/`); alone it is text.
    const hasPath = text.charAt(authority.length) === "/";
    if (!/[.:]/.test(host) && !hasPort && !hasPath) return undefined;
    return "http://" + text;
  }
  if (hasPort || isDottedHost(host)) return "https://" + text;
  return undefined;
}

/// Names and addresses that are not globally unique (BrowserURLResolver.isNonUniqueHost,
/// Chromium's `net::IsHostnameNonUnique`): private, shared and link-local IPv4, unique-local and
/// link-local IPv6, single-label hosts and the reserved or intranet suffixes.
function isNonUniqueHost(host: string): boolean {
  if (host.includes(":")) return /^(fc|fd|fe[89ab])/.test(host);
  const labels = host.split(".");
  if (labels.length === 4 && labels.every(isOctet)) {
    const [a, b] = labels.map(Number) as [number, number];
    return (
      a === 10 ||
      (a === 192 && b === 168) ||
      (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) ||
      (a === 100 && b >= 64 && b <= 127)
    );
  }
  if (labels.some((label) => !label)) return false;
  if (labels.length === 1) return !/^[0-9]+$/.test(host);
  return INTRANET_SUFFIXES.some((suffix) => host === suffix || host.endsWith("." + suffix));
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

/// Lowercased host (IPv6 brackets stripped) and whether a numeric port follows. A non-numeric
/// port gives an empty host.
function splitHostAndPort(authority: string): { host: string; hasPort: boolean } {
  const lower = authority.toLowerCase();
  if (lower.startsWith("[")) {
    const close = lower.indexOf("]");
    if (close < 0) return { host: "", hasPort: false };
    const host = lower.slice(1, close);
    const rest = lower.slice(close + 1);
    if (!rest) return { host, hasPort: false };
    return rest.startsWith(":") && isPort(rest.slice(1)) ? { host, hasPort: true } : { host: "", hasPort: false };
  }
  const colon = lower.indexOf(":");
  if (colon < 0) return { host: lower, hasPort: false };
  return isPort(lower.slice(colon + 1)) ? { host: lower.slice(0, colon), hasPort: true } : { host: "", hasPort: false };
}

/// `localhost`, `*.localhost`, `127.0.0.0/8`, `::1` and `0.0.0.0`.
function isLoopback(host: string): boolean {
  if (host === "localhost" || host.endsWith(".localhost") || host === "::1" || host === "0.0.0.0") return true;
  const octets = host.split(".");
  return octets.length === 4 && octets[0] === "127" && octets.every(isOctet);
}

const isOctet = (label: string) => /^[0-9]+$/.test(label) && Number(label) <= 255;

/// Two or more labels whose last looks like a TLD (letters, or a numeric IPv4 address).
function isDottedHost(host: string): boolean {
  const labels = host.split(".");
  if (labels.length < 2 || labels.some((label) => !label)) return false;
  if (labels.length === 4 && labels.every(isOctet)) return true;
  const tld = labels[labels.length - 1]!;
  return /^\p{L}{2,}$/u.test(tld) || tld.startsWith("xn--");
}

/// `node.js`, `readme.md`: one token, no port, no path, no `www.`, ending in a file extension.
function looksLikeFileName(text: string): boolean {
  if (/[/?#:]/.test(text)) return false;
  const lower = text.toLowerCase();
  if (lower.startsWith("www.")) return false;
  const dot = lower.lastIndexOf(".");
  return dot > 0 && FILE_EXTENSIONS.has(lower.slice(dot + 1));
}
