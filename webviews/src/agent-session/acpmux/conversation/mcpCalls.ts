// MCP tool calls as the transcript says them: one line naming what the call did to what ("Sent 4
// messages to Coordination hub", "Read Coordination hub"), never the harness's machine name
// (`mcp__codex_apps__send_message`, `codex_apps.send_message call`); and, once opened, the call's
// request and response pretty-printed with nested JSON strings parsed and the host's injected
// context blocks (`<in-app-browser-context>`) dropped.
import { createContext } from "react";
import type { Translate } from "../i18n";
import type { AcpmuxActivity } from "../model";
import {
  envelopeImages,
  formatToolText,
  losesNumbers,
  oneLine,
  peelEnvelope,
  printable,
  toolResult,
} from "./toolResult";
import { stripAnsi } from "./toolOutputModel";
import { experimentArm } from "../../../experiments/experiment";
import { toolRowWords } from "./toolRowWords.experiment";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type McpCall = {
  server: string;
  tool: string;
  /// The tool's arguments, as the harness passed them.
  args: unknown;
  /// The description retained on a normalized activity, including sparse updates.
  description?: string;
};

/// Claude Code's MCP tool name: `mcp__<server>__<tool>`.
const CLAUDE_NAME = /^(?:Run\s+)?mcp__(.+?)__(.+)$/;
/// Antigravity / Gemini single-underscore MCP names for known cmux/acpmux servers
/// (`Run mcp_cmux_cmux_exec`, `mcp_cmux_cu_click`, `mcp_cmux_computer_use_screenshot`).
const ANTIGRAVITY_NAME =
  /^(?:Run\s+)?mcp_(cmux[-_]computer[-_]use|cmux[-_]subsessions|cmux[-_]forum|cmux[-_]cloud[-_]repos|cmux[-_]sessions|cmux(?:[-_](?:next|app|dev))?|acpmux)_(.+)$/i;

/// The MCP server and tool a call ran, or nil for any other call. Claude Code names the call
/// `mcp__<server>__<tool>` with the arguments as its input; Codex nests them under
/// `{server, tool, arguments}`.
export function mcpCall(tool: Tool): McpCall | undefined {
  // Asked of every tool row on every reshape of the running turn, by several readers each; a row
  // that did not change keeps its object, so its input is parsed once, not on every record.
  // The key is every field readMcpCall reads, so an edited row is read again.
  const kept = mcpCalls.get(tool);
  if (
    kept &&
    kept.title === tool.title &&
    kept.inputSummary === tool.inputSummary &&
    kept.command === tool.command &&
    kept.description === tool.description &&
    kept.kind === tool.kind &&
    kept.provenance === tool.provenance
  )
    return kept.call;
  const call = readMcpCall(tool);
  const { title, inputSummary, command, description, kind, provenance } = tool;
  mcpCalls.set(tool, { title, inputSummary, command, description, kind, provenance, call });
  return call;
}

type KeptCall = Pick<Tool, "title" | "inputSummary" | "command" | "description" | "kind" | "provenance"> & {
  call: McpCall | undefined;
};
const mcpCalls = new WeakMap<Tool, KeptCall>();

const LEGACY_TITLE = /^([\w.-]+): ([\w.-]+)$/;

function hasMcpNamePrefix(title: string): boolean {
  const c = title.charCodeAt(0);
  if (c === 109 || c === 77) {
    return (
      title.length > 4 &&
      (title.charCodeAt(1) | 32) === 99 &&
      (title.charCodeAt(2) | 32) === 112 &&
      title.charCodeAt(3) === 95
    );
  }
  if (c === 82 || c === 114) {
    return title.length > 8 && (title.charCodeAt(1) | 32) === 117 && (title.charCodeAt(2) | 32) === 110;
  }
  return false;
}

function readMcpCall(tool: Tool): McpCall | undefined {
  const title = tool.title.trim();
  const name = hasMcpNamePrefix(title) ? (CLAUDE_NAME.exec(title) ?? ANTIGRAVITY_NAME.exec(title)) : null;
  if (name)
    return { server: name[1]!, tool: name[2]!, args: parseJSON(tool.inputSummary), description: tool.description };
  const raw = tool.inputSummary;
  if (!raw) return undefined;
  const canEnvelope = !tool.command && (raw.includes("arguments") || raw.includes("Arguments") || raw.includes("\\u"));
  const legacy = tool.kind === "other" && !tool.provenance ? LEGACY_TITLE.exec(tool.title) : null;
  if (!canEnvelope && !legacy) return undefined;
  const input = parseJSON(raw);
  if (!isRecord(input)) return undefined;
  if (!tool.command) {
    if (typeof input.server === "string" && typeof input.tool === "string" && "arguments" in input)
      return { server: input.server, tool: input.tool, args: input.arguments, description: tool.description };
    // Antigravity (`agy acp`) lazy MCP tool calls wrap server/tool/arguments in PascalCase
    // (`call_mcp_tool` with `{ ServerName, ToolName, Arguments }`).
    if (typeof input.ServerName === "string" && typeof input.ToolName === "string" && "Arguments" in input)
      return { server: input.ServerName, tool: input.ToolName, args: input.Arguments, description: tool.description };
  }
  // Older adopted Codex calls kept just the arguments and named the pair in their title.
  if (legacy) return { server: legacy[1]!, tool: legacy[2]!, args: input, description: tool.description };
  return undefined;
}

/// Calls of one server's tool group with their neighbors.
export function mcpKey(call: McpCall): string {
  return `${call.server}\u0000${call.tool}`;
}

/// What a call does, from its tool's first word.
export type McpAction = "message" | "read" | "list" | "search" | "create" | "start" | "update" | "delete" | "call";

const VERBS: Record<string, McpAction> = {
  send: "message",
  post: "message",
  reply: "message",
  message: "message",
  read: "read",
  get: "read",
  fetch: "read",
  view: "read",
  open: "read",
  show: "read",
  load: "read",
  list: "list",
  search: "search",
  find: "search",
  query: "search",
  lookup: "search",
  create: "create",
  add: "create",
  new: "create",
  start: "start",
  launch: "start",
  spawn: "start",
  update: "update",
  edit: "update",
  set: "update",
  rename: "update",
  patch: "update",
  delete: "delete",
  remove: "delete",
  archive: "delete",
  close: "delete",
};

function isWordSeparator(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  return c === 95 || c === 46 || c === 45 || c === 47 || c === 58 || isWsChar(text, index);
}

function isCamelBreak(prev: number, cur: number): boolean {
  return cur >= 65 && cur <= 90 && ((prev >= 97 && prev <= 122) || (prev >= 48 && prev <= 57));
}

function words(tool: string): string[] {
  const out: string[] = [];
  const len = tool.length;
  let i = 0;
  while (i < len) {
    while (i < len && isWordSeparator(tool, i)) i += 1;
    if (i >= len) break;
    const start = i;
    let prev = tool.charCodeAt(i);
    i += 1;
    while (i < len) {
      if (isWordSeparator(tool, i)) break;
      const cur = tool.charCodeAt(i);
      if (isCamelBreak(prev, cur)) break;
      prev = cur;
      i += 1;
    }
    out.push(tool.slice(start, i).toLowerCase());
  }
  return out;
}

function firstWord(tool: string): string {
  const len = tool.length;
  let i = 0;
  while (i < len && isWordSeparator(tool, i)) i += 1;
  if (i >= len) return "";
  const start = i;
  let prev = tool.charCodeAt(i);
  i += 1;
  while (i < len) {
    if (isWordSeparator(tool, i)) break;
    const cur = tool.charCodeAt(i);
    if (isCamelBreak(prev, cur)) break;
    prev = cur;
    i += 1;
  }
  return tool.slice(start, i).toLowerCase();
}

export function mcpAction(call: McpCall): McpAction {
  const head = firstWord(call.tool);
  return (Object.hasOwn(VERBS, head) ? VERBS[head] : undefined) ?? "call";
}

/// Whether a parsed MCP call is explicitly observational, regardless of its generic ACP kind. The first verb supplies the parsed
/// action; a later mutating word makes names such as `read_and_write` fail closed rather than
/// becoming read-only because they happen to start with `read`.
const MCP_MUTATING_WORDS = new Set([
  "write",
  "append",
  "truncate",
  "overwrite",
  "mutate",
  "modify",
  "execute",
  "run",
  "send",
  "post",
  "reply",
  "create",
  "add",
  "new",
  "start",
  "launch",
  "spawn",
  "update",
  "edit",
  "set",
  "rename",
  "patch",
  "delete",
  "remove",
  "archive",
  "close",
  "replace",
  "upload",
  "copy",
  "save",
  "put",
]);

export function mcpIsObservational(call: McpCall): boolean {
  const tokens = words(call.tool);
  const head = tokens[0] ?? "";
  const action = (Object.hasOwn(VERBS, head) ? VERBS[head] : undefined) ?? "call";
  if (action !== "read" && action !== "list" && action !== "search") return false;
  for (let i = 1; i < tokens.length; i += 1) {
    const token = tokens[i]!;
    if (MCP_MUTATING_WORDS.has(token)) return false;
    const verb = Object.hasOwn(VERBS, token) ? VERBS[token] : undefined;
    if (verb !== undefined && verb !== "read" && verb !== "list" && verb !== "search") return false;
  }
  return true;
}

/// Arguments that name what a call acts on, in the order they are tried.
const NAME_KEYS = [
  "title",
  "name",
  "subject",
  "path",
  "file_path",
  "filePath",
  "url",
  "query",
  "q",
  "pattern",
  "to",
  "recipient",
];
/// A message is named by whom it went to, never by its subject or body.
const MESSAGE_KEYS = ["to", "recipient", "title", "name"];
/// Arguments holding an id the run's other calls may name (`id`, `chat_id`, `threadId`), not words
/// that merely end in "id" (`valid`, `paid`).
const ID_KEY = /^(?:id|[a-zA-Z]+_id|[a-z]+Id)$/;

/// Ids to titles, from objects in the run's MCP requests and responses that carry both
/// (`{"id": "01a1…", "title": "Coordination hub"}`), so a call that names only an id reads by title.
export type McpNames = ReadonlyMap<string, string>;
const EMPTY_MCP_NAMES: McpNames = new Map();
export const McpNamesContext = createContext<McpNames>(EMPTY_MCP_NAMES);

const namesCache = new WeakMap<Tool, [string, string][]>();
/// Responses larger than this are not searched for names: a label must stay cheap to draw.
const NAMES_MAX_CHARS = 256_000;

function collectMcpPairs(pairs: [string, string][], value: unknown, depth: number): void {
  if (depth > 6 || pairs.length > 200) return;
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) collectMcpPairs(pairs, value[i], depth + 1);
  } else if (isRecord(value)) {
    const id = value.id ?? value.threadId ?? value.thread_id;
    const title = value.title ?? value.name;
    if (typeof id === "string" && typeof title === "string" && title.trim()) {
      pairs.push([id, cleanText(title).trim()]);
    }
    for (const key in value) {
      if (Object.hasOwn(value, key)) collectMcpPairs(pairs, value[key], depth + 1);
    }
  }
}

export function mcpNames(items: readonly AcpmuxActivity[] | undefined): McpNames {
  if (!items || items.length === 0) return EMPTY_MCP_NAMES;
  let names: Map<string, string> | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    let found = namesCache.get(tool);
    if (!found) {
      found = [];
      const parsed = mcpCall(tool);
      if (parsed) {
        if ((tool.output?.length ?? 0) <= NAMES_MAX_CHARS) collectMcpPairs(found, deepClean(mcpValue(tool.output)), 0);
        collectMcpPairs(found, parsed.args, 0);
      }
      namesCache.set(tool, found);
    }
    if (found.length === 0) continue;
    names ??= new Map<string, string>();
    for (let j = 0; j < found.length; j += 1) {
      const pair = found[j]!;
      if (!names.has(pair[0])) names.set(pair[0], pair[1]);
    }
  }
  if (!names) return EMPTY_MCP_NAMES;
  // A run whose names did not change gets the same map back: a chunk streamed to one call leaves
  // the context every MCP row reads (McpNamesContext) as it was, so no other row draws again.
  for (let i = 0; i < recentNames.length; i += 1) {
    const prior = recentNames[i]!;
    if (sameNames(prior, names)) return prior;
  }
  recentNames.unshift(names);
  if (recentNames.length > RECENT_NAMES) recentNames.pop();
  return names;
}

/// The last maps `mcpNames` handed out, newest first: one per row whose calls change at a time.
const RECENT_NAMES = 8;
const recentNames: McpNames[] = [];
function sameNames(a: McpNames, b: McpNames): boolean {
  if (a.size !== b.size) return false;
  for (const [id, title] of a) {
    if (b.get(id) !== title) return false;
  }
  return true;
}

/// What a call acts on: a name among its arguments, or an id the run's names resolve.
export function mcpTarget(call: McpCall, names: McpNames): string | undefined {
  const args = call.args;
  if (!isRecord(args)) return undefined;
  for (const key of mcpAction(call) === "message" ? MESSAGE_KEYS : NAME_KEYS) {
    const value = args[key];
    if (typeof value === "string" && value.trim() && value.length <= 200) return value.trim();
  }
  for (const key in args) {
    if (!Object.hasOwn(args, key)) continue;
    const value = args[key];
    if (ID_KEY.test(key) && typeof value === "string" && names.has(value)) return names.get(value);
  }
  return undefined;
}

/// The name a call has before it is humanized: Claude Code's `mcp__<server>__<tool>`, or Codex's
/// `<server>.<tool>`. Rows keep it in their opened details.
export function mcpRawName(tool: Tool, call: McpCall): string {
  const title = tool.title.trim();
  return CLAUDE_NAME.test(title) || ANTIGRAVITY_NAME.test(title) ? title : `${call.server}.${call.tool}`;
}

/// An MCP server's name in plain words: `codex_apps` reads "codex apps".
const SERVER_UNDERSCORES_RE = /_+/g;
const WHITESPACE_RUN_RE = /\s+/g;
const TRAILING_NEWLINE_RE = /\n\s*$/;

function serverWords(server: string): string {
  return server.replace(SERVER_UNDERSCORES_RE, " ").trim() || server;
}

/// A call in plain words where no translation is at hand (the running line, a permission's
/// subject): the server, then the tool's words and what it acts on, as in
/// "cmux-subsessions · start session sidebar-drag-bugs" or "cmux · list workspaces".
export function mcpPlainName(call: McpCall, names: McpNames = EMPTY_MCP_NAMES): string {
  const target = mcpTarget(call, names);
  const action = words(call.tool).join(" ") || call.tool;
  return `${serverWords(call.server)} · ${action}${target ? ` ${target}` : ""}`;
}

/// The plain name of a title that is an MCP tool id (`mcp__<server>__<tool>`), from the title
/// alone, or nil for any other title.
export function mcpTitleName(title: string): string | undefined {
  const name = CLAUDE_NAME.exec(title.trim());
  return name ? mcpPlainName({ server: name[1]!, tool: name[2]!, args: undefined }) : undefined;
}

/// A call no friendlier line names, as Claude Code words it: "Using repo: repo grep" while it runs,
/// "Used repo: repo grep" once done (Leo, 2026-11-03: "comparing claude code's to ours, we're not
/// faithfully following how they're doing stuff"). The tool part is its words and what it acts on.
export function mcpUsing(t: Translate, call: McpCall, running: boolean, names: McpNames = EMPTY_MCP_NAMES): string {
  const target = mcpTarget(call, names);
  const tool = `${words(call.tool).join(" ") || call.tool}${target ? ` ${target}` : ""}`;
  return t(running ? "tools.mcp.using" : "tools.mcp.used", { server: serverWords(call.server), tool });
}

/// The rest of the tool's name after its verb, for a call with no target: `read_chat` reads "chat".
function toolNoun(call: McpCall): string {
  const all = words(call.tool);
  const rest = mcpAction(call) === "call" ? all : all.slice(1);
  return rest.join(" ") || call.tool;
}

/// Verbs of tool names that are no English verb `VERBS` knows (`repo_grep`, `rg`), for the plain arm.
const PLAIN_VERBS: Record<string, McpAction> = { ...VERBS, grep: "search", rg: "search", ls: "list", cat: "read" };
/// Arguments that hold what a search looked for.
const QUERY_KEYS = ["query", "q", "pattern", "regex", "search", "text"];

/// A call's tool words without the server's name it repeats (`repo` + `repo_grep` reads "grep"),
/// and what those words do (`PLAIN_VERBS`).
function plainWords(call: McpCall): { words: string[]; action: McpAction } {
  const serverTokens = words(call.server);
  const all = words(call.tool);
  let at = 0;
  if (serverTokens.length <= 2) {
    const s0 = serverTokens[0];
    const s1 = serverTokens[1];
    while (at < all.length - 1 && (all[at] === s0 || all[at] === s1)) at += 1;
  } else {
    const server = new Set(serverTokens);
    while (at < all.length - 1 && server.has(all[at]!)) at += 1;
  }
  const rest = at === 0 ? all : all.slice(at);
  const head = rest[0] ?? "";
  return { words: rest, action: (Object.hasOwn(PLAIN_VERBS, head) ? PLAIN_VERBS[head] : undefined) ?? "call" };
}

/// The plain arm of tool-row-words: a verb and what it acted on, the server named once: "Searched
/// repo for “retry”", "Used repo: blame", "Used Linear". Undefined where today's line already reads
/// plainly (any call whose tool starts with a verb, or a message), which then keeps it.
function plainLabel(t: Translate, calls: readonly McpCall[], names: McpNames): string | undefined {
  const first = calls[0]!;
  if (mcpAction(first) !== "call") return undefined;
  const { words: rest, action } = plainWords(first);
  // A message keeps today's line: its words name whom it went to.
  if (action === "message") return undefined;
  const server = serverWords(first.server);
  const n = calls.length;
  const times = (line: string) => (n > 1 ? `${line} ×${n}` : line);
  if (action === "search") {
    let query: string | undefined;
    for (let i = 0; i < n; i += 1) {
      const callArgs = calls[i]!.args;
      let found: string | undefined;
      if (isRecord(callArgs)) {
        for (let k = 0; k < QUERY_KEYS.length; k += 1) {
          const raw = callArgs[QUERY_KEYS[k]!];
          if (typeof raw === "string" && raw.trim() !== "") {
            found = raw.replace(WHITESPACE_RUN_RE, " ").trim();
            break;
          }
        }
      }
      if (found === undefined) {
        query = undefined;
        break;
      }
      if (i === 0) {
        query = found;
      } else if (found !== query) {
        query = undefined;
        break;
      }
    }
    if (query && query.length <= 120) return times(t("tools.mcp.searchedFor", { server, query }));
    return times(t("tools.mcp.search", { target: server }));
  }
  if (action !== "call") {
    const target = mcpTarget(first, names);
    const noun = rest.slice(1).join(" ");
    const object = target ?? (noun ? `${server} ${noun}` : server);
    return times(t(`tools.mcp.${action}`, { target: object }));
  }
  const target = mcpTarget(first, names);
  const tool = rest.join(" ");
  if (!tool || tool === server)
    return times(target ? t("tools.mcp.used", { server, tool: target }) : t("tools.mcp.usedServer", { server }));
  return times(t("tools.mcp.used", { server, tool: target ? `${tool} ${target}` : tool }));
}

/// A finished call's line in tool-row-words' plain arm, or undefined on today's arm, for a call in
/// flight (it keeps its words), or where today's line already reads plainly.
export function mcpPlainLine(
  t: Translate,
  calls: readonly McpCall[],
  names: McpNames,
  running = false,
): string | undefined {
  return !running && experimentArm(toolRowWords) === "plain" ? plainLabel(t, calls, names) : undefined;
}

/// One line for a run of calls to one MCP tool.
export function mcpLabel(t: Translate, calls: readonly McpCall[], names: McpNames, running = false): string {
  const first = calls[0]!;
  const plain = mcpPlainLine(t, calls, names, running);
  if (plain) return plain;
  let target = mcpTarget(calls[0]!, names);
  for (let i = 1; i < calls.length; i += 1) {
    if (mcpTarget(calls[i]!, names) !== target) {
      target = undefined;
      break;
    }
  }
  const n = calls.length;
  const action = mcpAction(first);
  if (action === "message") {
    if (target) return n === 1 ? t("tools.mcp.message.one", { target }) : t("tools.mcp.message.other", { n, target });
    return n === 1 ? t("tools.mcp.message.oneBare") : t("tools.mcp.message.otherBare", { n });
  }
  // A start names what it started and its name: "Started session sidebar-drag-bugs".
  const noun = toolNoun(first);
  const object = target ? (action === "start" && noun !== first.tool ? `${noun} ${target}` : target) : noun;
  const line =
    action === "call"
      ? t(running ? "tools.mcp.using" : "tools.mcp.used", {
          server: serverWords(first.server),
          tool: target ? `${noun} ${target}` : noun,
        })
      : t(`tools.mcp.${action}`, { target: object });
  return n > 1 ? `${line} ×${n}` : line;
}

/// What a call is for, in the caller's own few words: a condensed tool's optional `description`
/// argument (acpmux's `pr_state`, `bg_start`, `run_wait`), as a shell call's Bash description. A
/// described call is titled with it and draws as its own row, as Claude Code desktop draws each
/// described call (Leo, 2026-11-03: "claude code desktop's summarization of tool calls/parsing of
/// them seem kinda good? we should bea bel to do that AND have condensed tools that are callable in
/// acpmux/cmux-next").
export function mcpDescription(call: McpCall): string | undefined {
  const value = call.description?.trim() || (isRecord(call.args) ? call.args.description : undefined);
  if (typeof value !== "string") return undefined;
  const line = value.replace(WHITESPACE_RUN_RE, " ").trim();
  return line || undefined;
}

export type McpOutcome = {
  /// The result's one-line outcome ("PR #33316 merged", "Background command completed").
  summary?: string;
  /// Whether the call failed by its own word (`status: "failed"`), though the call itself returned.
  failed: boolean;
};

/// A condensed tool's outcome: `structuredContent.summary` and `.status` (`ok`, `failed`,
/// `running`) when the result reaches the pane whole; else, for a described call, its text result's
/// first line, which the same tools write as that summary.
export function mcpOutcome(output: string | undefined, call: McpCall): McpOutcome | undefined {
  if (!output?.trim()) return undefined;
  const whole = parseJSON(output);
  const result = isRecord(whole) ? (isRecord(whole.result) ? whole.result : whole) : undefined;
  const structured = result && isRecord(result.structuredContent) ? result.structuredContent : undefined;
  const failed = structured?.status === "failed";
  const summary = typeof structured?.summary === "string" ? firstLine(structured.summary) : undefined;
  if (summary || failed) return { summary, failed };
  if (!mcpDescription(call)) return undefined;
  if (result) {
    const blocks = Array.isArray(result.content) ? result.content : undefined;
    const text = blocks?.find(
      (block): block is { text: string } => isRecord(block) && block.type === "text" && typeof block.text === "string",
    )?.text;
    const line = text === undefined ? undefined : firstLine(cleanText(text));
    return line ? { summary: line, failed: false } : undefined;
  }
  // JSON that is not an envelope (a bare value) has no line to quote.
  if (whole !== undefined) return undefined;
  const line = firstLine(cleanText(output));
  return line ? { summary: line, failed: false } : undefined;
}

/// A text's first non-empty line, or nil; a line of JSON is not a summary.
function firstLine(text: string): string | undefined {
  let start = 0;
  const len = text.length;
  while (start <= len) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const line = text.slice(start, end).trim();
    if (line) {
      const first = line.charCodeAt(0);
      if (first === 91 || first === 123) return undefined;
      return line.length > 200 ? `${line.slice(0, 199)}…` : line;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return undefined;
}

/// Tags of context a host injects into what an agent sees, never meant for the reader.
const INTERNAL_TAGS = [
  "in-app-browser-context",
  "system-reminder",
  "environment_context",
  "ide_selection",
  "ide_opened_file",
];
const CLOSING_INTERNAL_TAGS = INTERNAL_TAGS.map((tag) => `</${tag}>`);
const WS_CHAR = /\s/;
/// One closed block (text that merely names a tag keeps everything after it), never reaching into
/// another of its tag: anchored at the end, a lazy match would otherwise start at a block in the
/// middle and swallow the text up to the last one.
const BLOCK = `<(${INTERNAL_TAGS.join("|")})\\b[^>]*>(?:(?!<\\1\\b)[\\s\\S])*?</\\1>`;
const LEADING_BLOCK = new RegExp(`^\\s*${BLOCK}\\s*`);
const TRAILING_BLOCK = new RegExp(`\\s*${BLOCK}\\s*$`);

function isWsChar(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
  if (c < 128) return false;
  return WS_CHAR.test(text[index]!);
}

function hasLeadingInternalTag(text: string): boolean {
  let i = 0;
  const len = text.length;
  while (i < len && isWsChar(text, i)) i += 1;
  if (i >= len || text.charCodeAt(i) !== 60) return false;
  for (let t = 0; t < INTERNAL_TAGS.length; t += 1) {
    if (text.startsWith(INTERNAL_TAGS[t]!, i + 1)) return true;
  }
  return false;
}

function hasTrailingInternalTag(text: string): boolean {
  let end = text.length;
  while (end > 0 && isWsChar(text, end - 1)) end -= 1;
  if (end === 0 || text.charCodeAt(end - 1) !== 62) return false;
  for (let t = 0; t < CLOSING_INTERNAL_TAGS.length; t += 1) {
    const close = CLOSING_INTERNAL_TAGS[t]!;
    if (end >= close.length && text.startsWith(close, end - close.length)) return true;
  }
  return false;
}

/// `text` without the internal context blocks a host injected at its start or end. A block in the
/// middle is the text's own (a template or a file that quotes one) and stays.
export function cleanText(text: string): string {
  if (!text.includes("</")) return text;
  let out = text;
  if (hasLeadingInternalTag(out)) {
    for (let found = true; found;) {
      const next = out.replace(LEADING_BLOCK, "");
      found = next !== out;
      out = next;
    }
  }
  if (hasTrailingInternalTag(out)) {
    for (let found = true; found;) {
      const end = TRAILING_BLOCK.exec(out);
      found = Boolean(end);
      if (end) out = `${out.slice(0, end.index)}${TRAILING_NEWLINE_RE.test(end[0]) ? "\n" : ""}`;
    }
  }
  return out;
}

/// A JSON value with every string cleaned, and every string that holds JSON parsed in its place.
function deepClean(value: unknown, depth = 0): unknown {
  if (typeof value === "string") {
    // Parsed before it is cleaned: inside JSON text a block's line breaks are still escaped.
    // JSON holding a number a double would change stays the text it is, never parsed and rounded.
    if (depth < 8 && startsWithJsonContainer(value) && !losesNumbers(value)) {
      const parsed = parseJSON(value);
      if (parsed !== undefined) return deepClean(parsed, depth + 1);
    }
    return cleanText(value);
  }
  if (Array.isArray(value)) {
    let out: unknown[] | undefined;
    for (let i = 0; i < value.length; i += 1) {
      const entry = value[i];
      const cleaned = deepClean(entry, depth + 1);
      if (out) {
        out.push(cleaned);
      } else if (cleaned !== entry) {
        out = value.slice(0, i);
        out.push(cleaned);
      }
    }
    return out ?? value;
  }
  if (isRecord(value)) {
    let out: Record<string, unknown> | undefined;
    for (const key in value) {
      if (!Object.hasOwn(value, key)) continue;
      const entry = value[key];
      const cleaned = deepClean(entry, depth + 1);
      if (!out && cleaned !== entry) {
        out = {};
        for (const prevKey in value) {
          if (prevKey === key) break;
          if (Object.hasOwn(value, prevKey)) out[prevKey] = value[prevKey];
        }
      }
      if (out) out[key] = cleaned;
    }
    return out ?? value;
  }
  return value;
}

function unwrapMcpEnvelope(parsed: unknown, peeled: ReturnType<typeof peelEnvelope>): unknown {
  if (!peeled || peeled.rest.length) return parsed;
  let first: string | undefined;
  let texts: string[] | undefined;
  for (let i = 0; i < peeled.texts.length; i += 1) {
    const text = peeled.texts[i]!;
    if (!text.trim()) continue;
    if (first === undefined) {
      first = text;
    } else {
      if (!texts) texts = [first];
      texts.push(text);
    }
  }
  if (first === undefined) return parsed;
  return texts ?? first;
}

/// An MCP response as a value: an envelope that says only text unwrapped to its texts.
function mcpValue(output: string | undefined): unknown {
  if (!output) return undefined;
  const parsed = parseJSON(output);
  if (parsed === undefined) return output;
  return unwrapMcpEnvelope(parsed, oneLine(output) ? peelEnvelope(parsed) : undefined);
}

/// Whether the output is an envelope that holds more than text (structured content, an error's
/// data, a block that is not text), at its top or in an envelope its text holds, as toolResult.ts
/// reads text that is JSON again.
function holdsMore(output: string, depth = 0): boolean {
  if (depth > 6 || !oneLine(output)) return false;
  const parsed = parseJSON(output);
  const peeled = parsed === undefined ? undefined : peelEnvelope(parsed);
  if (!peeled) return false;
  if (peeled.rest.length) return true;
  return holdsMore(stripTrailingNewline(cleanText(peeled.texts.join("\n\n"))), depth + 1);
}

function stripTrailingNewline(text: string): string {
  return text.length > 0 && text.charCodeAt(text.length - 1) === 10 ? text.slice(0, -1) : text;
}

function isEmptyRecord(value: Record<string, unknown>): boolean {
  for (const key in value) {
    if (Object.hasOwn(value, key)) return false;
  }
  return true;
}

/// A value as the opened call shows it: text as itself, anything else as indented JSON.
export function prettyValue(value: unknown): string | undefined {
  // Nested too deep to indent (each level would indent every line below it): on one line, as it came.
  const raw = typeof value === "string" ? parseJSON(value) : value;
  if (raw !== undefined && !printable(raw))
    return typeof value === "string" ? stripTrailingNewline(value) : flat(value);
  const clean = deepClean(value);
  if (clean === undefined || clean === null || clean === "") return undefined;
  if (typeof clean === "string") return stripTrailingNewline(clean);
  if (isRecord(clean) && isEmptyRecord(clean)) return undefined;
  return JSON.stringify(clean, null, 2);
}

/// The opened call's response. `strip`: whether the call's strip shows its envelope's images
/// (toolImages.ts `stripsEnvelopeImages`).
export function prettyOutput(output: string | undefined, strip = false): string | undefined {
  if (!output) return undefined;
  const parsed = parseJSON(output);
  // JSON holding a number a double would change (a 64-bit ID) shows as it came, never parsed and
  // rounded, as toolResult.ts shows it.
  if (parsed !== undefined && losesNumbers(output)) return stripTrailingNewline(output);
  // An envelope whose images the strip shows reads as the tool row reads it: its text, without them.
  if (strip && envelopeImages(output).length) return toolResult(output, cleanText, true).text || undefined;
  if (parsed === undefined) {
    const clean = cleanText(output);
    return clean ? stripTrailingNewline(clean) : undefined;
  }
  const peeled = oneLine(output) ? peelEnvelope(parsed) : undefined;
  // An envelope that holds more than text reads exactly as the tool row reads it: its text, then
  // each other part as the JSON it is, never cleaned or parsed again (toolResult.ts).
  if (peeled && (peeled.rest.length > 0 || holdsMore(stripTrailingNewline(cleanText(peeled.texts.join("\n\n"))), 1))) {
    return toolResult(output, cleanText).text || undefined;
  }
  return prettyValue(unwrapMcpEnvelope(parsed, peeled));
}

/// The response as both its readable body and Find see it. Keep the MCP reader's recursive
/// context cleaning, then remove terminal controls and classify without peeling its text again.
export function mcpOutputResult(output: string | undefined, strip: boolean, name: string) {
  const text = prettyOutput(output, strip);
  return text ? formatToolText(stripAnsi(text), { title: name }) : undefined;
}

function flat(value: unknown): string | undefined {
  try {
    return JSON.stringify(value);
  } catch {
    return undefined;
  }
}

function startsWithJsonContainer(text: string): boolean {
  let i = 0;
  const len = text.length;
  while (i < len && isWsChar(text, i)) i += 1;
  if (i >= len) return false;
  const c = text.charCodeAt(i);
  return c === 123 || c === 91;
}

function parseJSON(text: string | undefined): unknown {
  if (!text) return undefined;
  let i = 0;
  const len = text.length;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 10 && c !== 13) break;
    i += 1;
  }
  if (i >= len) return undefined;
  const first = text.charCodeAt(i);
  if (
    first !== 123 &&
    first !== 91 &&
    first !== 34 &&
    first !== 45 &&
    (first < 48 || first > 57) &&
    first !== 116 &&
    first !== 102 &&
    first !== 110
  ) {
    return undefined;
  }
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}
