// l10n-allow-file: harness tool names and the English verbs acpmux already titles Claude Code's calls with.
// One tool, one look, whichever harness ran it: each harness's own names for its built-in tools, and
// the title and input shapes they reach the page in, read as one canonical tool and its input
// (`canonicalCall`), so a Gemini `read_file` reads "Read foo.ts" as a Claude Code Read does. What
// each harness sends, from its ACP adapter (gap sweep 2026-11-05, harness-render-contracts.md § 9):
//   Claude Code  acpmux titles the call (claude_stdio/mod.rs `tool_title`): "Read <file>",
//                "Grep <pattern>", "Glob <pattern>", "Fetch <url>", "Search <query>", the command, and
//                the input as sent ({file_path}, {pattern, path}, {url}, {query}, {command}). Grep and
//                Glob come with kind "read", WebSearch with "fetch".
//   Codex        cmux-codex-acp titles a parsed command "Read <file>", "Search <query>", "List <dir>"
//                (kinds read, search, search), a web search "Search <query>" or "Web search" (fetch),
//                a file change "Write|Edit|Delete <file>"; the input is {command, cwd, commandLine}.
//   Gemini CLI   no input at all; the title is the call's description (packages/core tools): read_file
//                "src/foo.ts" (read, with its location), grep_search "'pat' within dir" and glob
//                "'pat' within dir" (search), list_directory "dir" (search), web_fetch "Fetching
//                content from: <url>" (fetch), google_web_search `Searching the web for: "q"`
//                (search), write_file "Writing to <path>" and replace "<path>: old => new" (edit).
//   opencode     the tool's name ("read", "grep", "webfetch") until it runs, then its own short title
//                (a file name for a read); the input as sent ({filePath} or {path}, {pattern, path},
//                {url}, {query}, {command}).
//   pi           the tool's name: read/edit/write {path}, grep {pattern, path}, find {pattern}, ls {path}.
//   Muse         "<name>: <subject>" ("read_file: src/parser.rs").
import type { AcpmuxActivity } from "./model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// What a call does, whatever its harness named it.
export type CanonicalTool =
  | "read"
  | "search"
  | "glob"
  | "list"
  | "fetch"
  | "websearch"
  | "shell"
  | "edit"
  | "write"
  | "todo"
  | "task";

/// A call's input, in one spelling: the file it reads or changes, the pattern it searches for, the
/// page it fetches, the words it searches the web for, the command it runs. Only what it said.
export type CanonicalInput = { path?: string; pattern?: string; url?: string; query?: string; command?: string };

export type CanonicalCall = { tool: CanonicalTool; input: CanonicalInput };

export type Harness = "claude" | "codex" | "gemini" | "opencode" | "pi" | "muse";

/// Each harness's names for its built-in tools. A name reads case-blind (`toolForName`).
export const HARNESS_TOOL_NAMES: Record<Harness, Record<string, CanonicalTool>> = {
  claude: {
    Read: "read",
    NotebookRead: "read",
    Grep: "search",
    Glob: "glob",
    WebFetch: "fetch",
    Fetch: "fetch",
    WebSearch: "websearch",
    Bash: "shell",
    Edit: "edit",
    MultiEdit: "edit",
    NotebookEdit: "edit",
    Write: "write",
    TodoWrite: "todo",
    Task: "task",
    Agent: "task",
  },
  codex: {
    Read: "read",
    Search: "search",
    List: "list",
    shell: "shell",
    local_shell: "shell",
    exec_command: "shell",
    apply_patch: "edit",
    Edit: "edit",
    Write: "write",
    read_file: "read",
    web_search: "websearch",
    update_plan: "todo",
  },
  gemini: {
    read_file: "read",
    read_many_files: "read",
    grep_search: "search",
    search_file_content: "search",
    glob: "glob",
    list_directory: "list",
    web_fetch: "fetch",
    google_web_search: "websearch",
    run_shell_command: "shell",
    replace: "edit",
    write_file: "write",
    write_todos: "todo",
  },
  opencode: {
    read: "read",
    grep: "search",
    glob: "glob",
    list: "list",
    webfetch: "fetch",
    websearch: "websearch",
    bash: "shell",
    shell: "shell",
    edit: "edit",
    multiedit: "edit",
    patch: "edit",
    write: "write",
    todowrite: "todo",
    task: "task",
    subagent: "task",
  },
  pi: { read: "read", grep: "search", find: "glob", ls: "list", bash: "shell", edit: "edit", write: "write" },
  muse: { read_file: "read", write_todos: "todo" },
};

/// Every harness's names, case-blind. Two harnesses that share a name mean one tool by it.
const LOWER_ENTRIES: Array<[string, CanonicalTool]> = [];
const EXACT_ENTRIES: Array<[string, CanonicalTool]> = [];
let MAX_NAME_LEN = 0;
for (const names of Object.values(HARNESS_TOOL_NAMES)) {
  for (const [name, tool] of Object.entries(names)) {
    const lower = name.toLowerCase();
    LOWER_ENTRIES.push([lower, tool]);
    EXACT_ENTRIES.push([name, tool], [lower, tool]);
    if (lower.length > MAX_NAME_LEN) MAX_NAME_LEN = lower.length;
  }
}
const BY_NAME: ReadonlyMap<string, CanonicalTool> = new Map(LOWER_ENTRIES);
/// Direct exact-case + lowercase lookup table so common names avoid trim/toLowerCase allocations.
const BY_EXACT_NAME: ReadonlyMap<string, CanonicalTool> = new Map(EXACT_ENTRIES);

const WS_CHAR_RE = /\s/;

function isWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
  if (c < 160) return false;
  return WS_CHAR_RE.test(text[index]!);
}

function isLineTerminator(c: number): boolean {
  return c === 10 || c === 13 || c === 0x2028 || c === 0x2029;
}

/// The canonical tool a harness's name stands for, or undefined for a name no table knows.
export function toolForName(name: string): CanonicalTool | undefined {
  const exact = BY_EXACT_NAME.get(name);
  if (exact !== undefined) return exact;
  const len = name.length;
  if (len === 0) return undefined;
  let start = 0;
  while (start < len && isWsAt(name, start)) start += 1;
  let end = len;
  while (end > start && isWsAt(name, end - 1)) end -= 1;
  const trimmedLen = end - start;
  if (trimmedLen === 0 || trimmedLen > MAX_NAME_LEN) return undefined;
  let needsLower = false;
  for (let i = start; i < end; i += 1) {
    const c = name.charCodeAt(i);
    if ((c >= 65 && c <= 90) || c >= 128) {
      needsLower = true;
      break;
    }
  }
  if (!needsLower) {
    return start === 0 && end === len ? undefined : BY_NAME.get(name.slice(start, end));
  }
  const slice = start === 0 && end === len ? name : name.slice(start, end);
  return BY_NAME.get(slice.toLowerCase());
}

/// The verb a canonical call's row starts with, as acpmux titles Claude Code's calls; a search reads
/// "Search", as Codex and plain English say it.
export const CANONICAL_VERB: Record<CanonicalTool, string> = {
  read: "Read",
  search: "Search",
  glob: "Glob",
  list: "List",
  fetch: "Fetch",
  websearch: "Search",
  shell: "Run",
  edit: "Edit",
  write: "Write",
  todo: "Update todos",
  task: "Agent",
};

/// The ACP kind a canonical tool has, so every harness's call groups, counts and draws its glyph by
/// what it did: Claude Code's Grep and Glob search (acpmux sends them as "read"), Gemini's web search
/// goes to the web (Gemini sends "search").
const CANONICAL_KIND: Partial<Record<CanonicalTool, string>> = {
  read: "read",
  search: "search",
  glob: "search",
  list: "search",
  fetch: "fetch",
  websearch: "fetch",
  shell: "execute",
  edit: "edit",
  write: "edit",
};

const KIND_READ = new WeakMap<Tool, string | undefined>();

/// The ACP kind a call is drawn by: its canonical tool's, else the kind its harness sent.
export function toolKind(tool: Tool): string | undefined {
  if (KIND_READ.has(tool)) return KIND_READ.get(tool);
  if (READ.has(tool)) {
    const call = READ.get(tool);
    const kind = (call && CANONICAL_KIND[call.tool]) ?? tool.kind;
    KIND_READ.set(tool, kind);
    return kind;
  }
  const kind = readKind(tool);
  KIND_READ.set(tool, kind);
  return kind;
}

/// Computes `toolKind(tool)` without parsing `tool.inputSummary`: after named-tool and Gemini
/// fetch/web-search checks, every remaining branch in `readCall` either returns a canonical tool
/// whose `CANONICAL_KIND` equals `tool.kind` or returns `undefined` (falling back to `tool.kind`).
function readKind(tool: Tool): string | undefined {
  if (tool.kind === "execute") return "execute";
  const title = tool.title?.trim() ?? "";
  if (title.length > 0) {
    const headEnd = firstWordEnd(title);
    const cleanEnd = headEnd > 0 && title.charCodeAt(headEnd - 1) === 58 ? headEnd - 1 : headEnd;
    if (cleanEnd > 0) {
      const head = cleanEnd === title.length ? title : title.slice(0, cleanEnd);
      const named = toolForName(head);
      if (named) return CANONICAL_KIND[disambiguate(named, tool.kind)] ?? tool.kind;
    }
    if (matchGeminiFetch(title) !== undefined) return "fetch";
    if (matchGeminiWebSearch(title) !== undefined) return "fetch";
  }
  return tool.kind;
}

const GEMINI_FETCH_PREFIX = "Fetching content from:";
const GEMINI_WEB_SEARCH_PREFIX = "Searching the web for:";
const GEMINI_WRITE_PREFIX = "Writing to";
const GEMINI_PATTERN = /^'(.+?)'(?:\s+in\s+\S+)?(?:\s+within\s+.+)?$/;
const GEMINI_REPLACE = /^(.+?):\s.*=>/;

function firstWordEnd(title: string): number {
  const len = title.length;
  for (let i = 0; i < len; i += 1) {
    if (isWsAt(title, i)) return i;
  }
  return len;
}

function matchGeminiFetch(title: string): string | undefined {
  if (!title.startsWith(GEMINI_FETCH_PREFIX)) return undefined;
  let i = GEMINI_FETCH_PREFIX.length;
  const len = title.length;
  while (i < len && isWsAt(title, i)) i += 1;
  if (i >= len) return undefined;
  const start = i;
  while (i < len && !isWsAt(title, i)) i += 1;
  return title.slice(start, i);
}

function matchGeminiWebSearch(title: string): string | undefined {
  if (!title.startsWith(GEMINI_WEB_SEARCH_PREFIX)) return undefined;
  let i = GEMINI_WEB_SEARCH_PREFIX.length;
  const len = title.length;
  while (i < len && isWsAt(title, i)) i += 1;
  if (i >= len || title.charCodeAt(i) !== 34) return undefined;
  let end = len;
  while (end > i + 1 && isWsAt(title, end - 1)) end -= 1;
  if (end - 1 <= i || title.charCodeAt(end - 1) !== 34) return undefined;
  for (let k = i + 1; k < end - 1; k += 1) {
    if (isLineTerminator(title.charCodeAt(k))) return undefined;
  }
  return title.slice(i + 1, end - 1);
}

function matchGeminiWrite(title: string): string | undefined {
  if (!title.startsWith(GEMINI_WRITE_PREFIX)) return undefined;
  let i = GEMINI_WRITE_PREFIX.length;
  const len = title.length;
  if (i >= len || !isWsAt(title, i)) return undefined;
  while (i < len && isWsAt(title, i)) i += 1;
  if (i >= len) return undefined;
  for (let k = i; k < len; k += 1) {
    if (isLineTerminator(title.charCodeAt(k))) return undefined;
  }
  return title.slice(i).trim();
}

function matchGeminiReplace(title: string): string | undefined {
  const arrow = title.indexOf("=>");
  if (arrow < 3) return undefined;
  for (let k = 0; k < arrow; k += 1) {
    if (isLineTerminator(title.charCodeAt(k))) {
      return GEMINI_REPLACE.exec(title)?.[1];
    }
  }
  let colon = title.indexOf(":", 1);
  while (colon > 0 && colon + 1 < arrow) {
    if (isWsAt(title, colon + 1)) return title.slice(0, colon);
    colon = title.indexOf(":", colon + 1);
  }
  return undefined;
}

/// A call's canonical tool and input, read from its title's name and its input's shape, or undefined
/// for a call none of the harnesses' tables or shapes name (an MCP tool, a harness's own tool).
export function canonicalCall(tool: Tool): CanonicalCall | undefined {
  // A call's snapshot never changes (an update makes a new one), and groups, summaries and rows each
  // ask about it as a transcript draws.
  if (READ.has(tool)) return READ.get(tool);
  const call = readCall(tool);
  READ.set(tool, call);
  return call;
}

const READ = new WeakMap<Tool, CanonicalCall | undefined>();

function mayHaveCanonicalInputKeys(summary: string): boolean {
  return (
    summary.includes("path") ||
    summary.includes("Path") ||
    summary.includes("pattern") ||
    summary.includes("regex") ||
    summary.includes("url") ||
    summary.includes("query") ||
    summary.includes('"q"') ||
    summary.includes("\\u")
  );
}

function readCall(tool: Tool): CanonicalCall | undefined {
  const title = tool.title?.trim() ?? "";
  // "Read App.tsx", "read", "read_file: src/parser.rs": the title's first word names the tool.
  const wordEnd = firstWordEnd(title);
  const headEnd = wordEnd > 0 && title.charCodeAt(wordEnd - 1) === 58 ? wordEnd - 1 : wordEnd;
  const head = headEnd === title.length ? title : title.slice(0, headEnd);
  const named = head ? toolForName(head) : undefined;

  const summary = tool.inputSummary;
  const needRawForFallback = tool.kind !== "execute" && !named && (tool.kind === "read" || tool.kind === "search");
  const raw = summary && (needRawForFallback || mayHaveCanonicalInputKeys(summary)) ? parseInput(summary) : undefined;
  const input = inputOf(raw, tool);

  // A shell's title is its command line: `grep -rn foo`, `ls src` and `find .` ran a command, not
  // opencode's grep or pi's ls and find.
  if (tool.kind === "execute") return named === "shell" || input.command ? { tool: "shell", input } : undefined;
  if (named) {
    let rStart = headEnd;
    const len = title.length;
    if (rStart < len && title.charCodeAt(rStart) === 58) rStart += 1;
    while (rStart < len && isWsAt(title, rStart)) rStart += 1;
    let rest = rStart < len ? title.slice(rStart) : "";
    if (head === "Search" && rest.startsWith("for ")) rest = rest.slice(4);
    return {
      tool: disambiguate(named, tool.kind),
      input: withTitleSubject(named, input, rest, tool.kind),
    };
  }
  // Gemini CLI's descriptions.
  const fetchUrl = matchGeminiFetch(title);
  if (fetchUrl !== undefined) return { tool: "fetch", input: { url: fetchUrl, ...input } };
  const searchQuery = matchGeminiWebSearch(title);
  if (searchQuery !== undefined) return { tool: "websearch", input: { query: searchQuery, ...input } };
  if (tool.kind === "edit") {
    const writePath = matchGeminiWrite(title);
    if (writePath !== undefined) return { tool: "write", input: { path: writePath, ...input } };
    // "<path>: old => new"; a location names the file even when its path has a space or a colon.
    const replacePath = matchGeminiReplace(title);
    if (replacePath !== undefined) return { tool: "edit", input: { path: replacePath, ...input } };
  }
  if (tool.kind === "search" && title.charCodeAt(0) === 39) {
    const match = GEMINI_PATTERN.exec(title);
    if (match) {
      const pattern = match[1]!;
      return { tool: looksLikeGlob(pattern) ? "glob" : "search", input: { pattern, ...input } };
    }
  }
  // A title that is its subject (Gemini's read_file and list_directory, opencode's finished read):
  // the kind and the input say what the call did.
  if (tool.kind === "read" && input.path) return { tool: "read", input };
  if (tool.kind === "read" && !raw && looksLikePath(title)) return { tool: "read", input: { path: title } };
  if (tool.kind === "search" && input.pattern) return { tool: looksLikeGlob(input.pattern) ? "glob" : "search", input };
  // Gemini's list_directory: its folder, which may be a bare name ("src").
  if (tool.kind === "search" && !raw && (looksLikePath(title) || isBareName(title)))
    return { tool: "list", input: { path: title } };
  if (tool.kind === "fetch" && input.url) return { tool: "fetch", input };
  if (tool.kind === "fetch" && input.query) return { tool: "websearch", input };
  return undefined;
}

/// One name for two tools: Claude Code's and Codex's "Search" is a web search when it goes to the web.
function disambiguate(tool: CanonicalTool, kind: string | undefined): CanonicalTool {
  return tool === "search" && kind === "fetch" ? "websearch" : tool;
}

/// The input, with the subject a "<Verb> <subject>" title names where the input does not say it.
function withTitleSubject(
  tool: CanonicalTool,
  input: CanonicalInput,
  subject: string,
  kind: string | undefined,
): CanonicalInput {
  if (!subject) return input;
  switch (disambiguate(tool, kind)) {
    case "search":
    case "glob":
      return { pattern: subject, ...input };
    case "websearch":
      return { query: subject, ...input };
    case "fetch":
      return { url: subject, ...input };
    default:
      return input;
  }
}

function firstTrimmedString(raw: Record<string, unknown>, k1: string, k2?: string): string | undefined {
  const v1 = raw[k1];
  if (typeof v1 === "string") {
    const t = v1.trim();
    if (t) return t;
  }
  if (k2 !== undefined) {
    const v2 = raw[k2];
    if (typeof v2 === "string") {
      const t = v2.trim();
      if (t) return t;
    }
  }
  return undefined;
}

function firstPathField(raw: Record<string, unknown>): string | undefined {
  const keys = ["file_path", "filePath", "absolute_path", "notebook_path", "path", "dir_path"] as const;
  for (let i = 0; i < keys.length; i += 1) {
    const value = raw[keys[i]!];
    if (typeof value === "string") {
      const trimmed = value.trim();
      if (trimmed) return trimmed;
    }
  }
  return undefined;
}

/// The input fields the harnesses spell their own way, read as one.
function inputOf(raw: Record<string, unknown> | undefined, tool: Tool): CanonicalInput {
  const input: CanonicalInput = {};
  let path = raw ? firstPathField(raw) : undefined;
  if (!path && tool.locations) {
    const locs = tool.locations;
    for (let i = 0; i < locs.length; i += 1) {
      const p = locs[i]!.path;
      if (p) {
        path = p;
        break;
      }
    }
  }
  if (path) input.path = path;
  if (raw) {
    const pattern = firstTrimmedString(raw, "pattern", "regex");
    if (pattern) input.pattern = pattern;
    const url = firstTrimmedString(raw, "url");
    if (url) input.url = url;
    const query = firstTrimmedString(raw, "query", "q");
    if (query) input.query = query;
  }
  const command = tool.command?.trim();
  if (command) input.command = command;
  return input;
}

/// A file pattern rather than a text one: `**/*.ts`, `*.md`, `src/*.ts`, `src/{a,b}.ts`. A `*` opens
/// a glob only at the start or after `/` (`foo*bar`, `foo.*bar` repeat in a regex).
function looksLikeGlob(pattern: string): boolean {
  const len = pattern.length;
  if (len === 0) return false;
  if (pattern.charCodeAt(0) === 42 || pattern.includes("/*")) return true;
  let brace = pattern.indexOf("{");
  while (brace >= 0) {
    let hasComma = false;
    let j = brace + 1;
    while (j < len) {
      const c = pattern.charCodeAt(j);
      if (c === 125) {
        if (hasComma) return true;
        break;
      }
      if (c === 44) hasComma = true;
      j += 1;
    }
    brace = pattern.indexOf("{", j + 1);
  }
  return false;
}

function isWordDotDash(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 95 || c === 46 || c === 45;
}

function isAsciiAlnum(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57);
}

function isBareName(text: string): boolean {
  const len = text.length;
  if (len === 0) return false;
  for (let i = 0; i < len; i += 1) {
    if (!isWordDotDash(text.charCodeAt(i))) return false;
  }
  return true;
}

/// `text` reads as one path: a folder in it, or a file name with an extension.
function looksLikePath(text: string): boolean {
  const len = text.length;
  if (len === 0) return false;
  let hasSlash = false;
  let allWordDotDash = true;
  let lastDot = -1;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 123 || c === 125 || c === 34 || c === 39 || isWsAt(text, i)) return false;
    if (c === 47) hasSlash = true;
    if (c === 46) lastDot = i;
    if (allWordDotDash && !isWordDotDash(c)) allWordDotDash = false;
  }
  if (hasSlash) return true;
  if (!allWordDotDash || lastDot <= 0) return false;
  const extLen = len - lastDot - 1;
  if (extLen < 1 || extLen > 12) return false;
  for (let i = lastDot + 1; i < len; i += 1) {
    if (!isAsciiAlnum(text.charCodeAt(i))) return false;
  }
  return true;
}

function parseInput(summary: string | undefined): Record<string, unknown> | undefined {
  if (!summary) return undefined;
  try {
    const value: unknown = JSON.parse(summary);
    return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}
