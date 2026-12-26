// A call to the cmux-forum MCP server's post, reply or search tool (cmux-tui acpmux forum_mcp.rs),
// read into what ForumCallCard draws: the thread's title, space, reply count and a link into it, or
// a search's hits. Leo, 2026-11-22: "i wonder if that's also grounds for a new type of tool call
// appearance in the gui". The server answers with one JSON object as its result text:
//   {"forum":"post","thread":{number,title,space,state,comments,url}}
//   {"forum":"reply","thread":{...},"comment":{"id":N}}
//   {"forum":"search","query":"...","hits":[{number,title,space,state,comments,snippet}]}
// Claude names the call `mcp__cmux-forum__post`, Codex nests it as {server, tool, arguments}, and a
// title may read `cmux-forum.post`. The server's other tools (announce, rules, ack) are not these:
// they keep their MCP rows.
import type { AcpmuxActivity } from "../model";
import { safeHref } from "../replyHref";
import type { McpCall } from "./mcpCalls";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// post, reply, search: the cmux-forum MCP server's tools (this file) and the agent-forum CLI's
/// commands of the same names; show, list, ask, close: the CLI's alone (forumShellCalls.ts).
export type ForumTool = "post" | "reply" | "search" | "show" | "list" | "ask" | "close";

export type ForumThreadRef = {
  number?: number;
  /// `hosted` or `hq` when the agent-forum CLI named the forum the thread is on.
  mark?: string;
  title?: string;
  space?: string;
  /// question, finding, article, research: the agent-forum CLI's tag for the thread.
  kind?: string;
  state?: string;
  comments?: number;
  /// An https link into the thread, when the forum gave one.
  url?: string;
  snippet?: string;
  /// YYYY-MM-DD the thread last changed.
  updated?: string;
};

export type ForumCall = {
  tool: ForumTool;
  status: "running" | "done" | "failed";
  /// post: the thread made; reply: the thread replied on. From the result once there, else from
  /// the call's arguments.
  thread?: ForumThreadRef;
  /// The text the agent posted or replied with (the arguments' body).
  body?: string;
  query?: string;
  hits: ForumThreadRef[];
  /// A failed call's first line of error text.
  error?: string;
  /// close: answered, but the thread stays open (the CLI closes only threads this lane filed).
  stillOpen?: boolean;
  /// ask: refused, an open thread asks this already (that thread is `thread`).
  refused?: boolean;
  /// The agent cut the CLI's answer (`| head`, `| grep`): `hits` and a thread's `comments` are what
  /// it kept, not all there are, so the card names no count.
  partial?: boolean;
};

const SERVER = /^cmux[-_]forum$/i;
const TOOLS: Record<string, "post" | "reply" | "search"> = { post: "post", reply: "reply", search: "search" };
const DOTTED = /^cmux[-_]forum[.:](post|reply|search)\b/i;
const MAX_HITS = 10;
const RESULT_KEYS = ["structuredContent", "result", "content", "text", "output"] as const;
const ERROR_KEYS = ["content", "text", "error", "message"] as const;
const WS_RE = /\s/;

type KeptForumCall = Pick<Tool, "title" | "inputSummary" | "status" | "output"> & {
  named: McpCall | undefined;
  call: ForumCall | undefined;
};
const forumCallCache = new WeakMap<Tool, KeptForumCall>();

function isForumServer(server: string): boolean {
  if (server.length !== 10) return false;
  if (server === "cmux-forum" || server === "cmux_forum") return true;
  return SERVER.test(server);
}

function firstNonWs(text: string): number {
  let i = 0;
  const len = text.length;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12) i += 1;
    else if (c >= 160 && WS_RE.test(text[i]!)) i += 1;
    else break;
  }
  return i;
}

function hasDottedForumPrefix(title: string): boolean {
  const i = firstNonWs(title);
  if (title.length - i < 15) return false;
  return (
    (title.charCodeAt(i) | 32) === 99 /* c */ &&
    (title.charCodeAt(i + 1) | 32) === 109 /* m */ &&
    (title.charCodeAt(i + 2) | 32) === 117 /* u */ &&
    (title.charCodeAt(i + 3) | 32) === 120 /* x */
  );
}

/// The forum call `tool` made, or nil for any other call. `named` is its parsed MCP name, when it
/// has one (mcpCalls.ts `mcpCall`).
export function forumCall(tool: Tool, named: McpCall | undefined): ForumCall | undefined {
  // Fast non-forum reject before WeakMap lookup: 99%+ of calls are not cmux-forum.
  if (named) {
    if (!isForumServer(named.server)) return undefined;
  } else if (!hasDottedForumPrefix(tool.title)) {
    return undefined;
  }
  const kept = forumCallCache.get(tool);
  if (
    kept &&
    kept.named === named &&
    kept.title === tool.title &&
    kept.inputSummary === tool.inputSummary &&
    kept.status === tool.status &&
    kept.output === tool.output
  ) {
    return kept.call;
  }
  const call = readForumCall(tool, named);
  forumCallCache.set(tool, {
    named,
    title: tool.title,
    inputSummary: tool.inputSummary,
    status: tool.status,
    output: tool.output,
    call,
  });
  return call;
}

function readForumCall(tool: Tool, named: McpCall | undefined): ForumCall | undefined {
  let which: "post" | "reply" | "search" | undefined;
  let args: unknown;
  if (named) {
    which = TOOLS[named.tool.toLowerCase()];
    args = named.args;
  } else {
    const dotted = DOTTED.exec(tool.title.trim());
    if (!dotted) return undefined;
    which = TOOLS[dotted[1]!.toLowerCase()];
    args = parseJSON(tool.inputSummary);
  }
  if (!which) return undefined;
  const input = isRecord(args) ? args : {};
  const running = tool.status === "pending" || tool.status === "in_progress";
  const result = running ? undefined : findResult(parseJSON(tool.output), which, 0);
  // A finished call whose result is not the forum's answer (a server older than this card) keeps
  // its plain MCP row.
  if (!running && tool.status !== "failed" && !result) return undefined;
  const failed = !running && !result;
  const call: ForumCall = {
    tool: which,
    status: running ? "running" : failed ? "failed" : "done",
    body: str(input.body),
    query: str(result?.query) ?? str(input.query),
    hits: [],
  };
  if (which === "search") {
    const rawHits = result?.hits;
    if (Array.isArray(rawHits)) {
      for (let i = 0; i < rawHits.length && call.hits.length < MAX_HITS; i += 1) {
        const hit = rawHits[i];
        if (isRecord(hit)) call.hits.push(threadOf(hit));
      }
    }
  } else {
    const fromResult = isRecord(result?.thread) ? threadOf(result.thread) : undefined;
    call.thread = fromResult ?? {
      number: num(input.thread),
      title: str(input.title),
      space: str(input.space),
    };
  }
  if (call.status === "failed") call.error = errorLine(tool.output);
  return call;
}

/// The result object anywhere in `value`: itself, an MCP result's text block or structured content,
/// a few levels down.
function findResult(value: unknown, which: ForumTool, depth: number): Record<string, unknown> | undefined {
  if (depth > 4 || value === undefined || value === null) return undefined;
  if (typeof value === "string") {
    const i = firstNonWs(value);
    if (i >= value.length) return undefined;
    const c = value.charCodeAt(i);
    if (c !== 123 /* { */ && c !== 91 /* [ */) return undefined;
    const parsed = parseJSON(value);
    return parsed !== value ? findResult(parsed, which, depth + 1) : undefined;
  }
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      const found = findResult(value[i], which, depth + 1);
      if (found) return found;
    }
    return undefined;
  }
  if (!isRecord(value)) return undefined;
  if (value.isError === true) return undefined;
  if (value.forum === which) return value;
  for (let i = 0; i < RESULT_KEYS.length; i += 1) {
    const key = RESULT_KEYS[i]!;
    const child = value[key];
    if (child !== undefined) {
      const found = findResult(child, which, depth + 1);
      if (found) return found;
    }
  }
  return undefined;
}

function threadOf(raw: Record<string, unknown>): ForumThreadRef {
  // Tool output is untrusted: only an https link is drawn.
  const href = typeof raw.url === "string" ? safeHref(raw.url) : undefined;
  return {
    number: num(raw.number),
    title: str(raw.title),
    space: str(raw.space),
    state: str(raw.state),
    comments: typeof raw.comments === "number" && Number.isFinite(raw.comments) ? raw.comments : undefined,
    url: href?.startsWith("https://") ? href : undefined,
    snippet: str(raw.snippet),
  };
}

/// The first line of a failed call's text: the server's own message ("The hosted forum is not set
/// up on this machine ...").
function errorLine(output: string | undefined): string | undefined {
  let foundText: string | undefined;
  const collect = (value: unknown, depth: number) => {
    if (depth > 4 || foundText !== undefined) return;
    if (typeof value === "string") {
      const parsed = parseJSON(value);
      if (parsed !== value) {
        collect(parsed, depth + 1);
        return;
      }
      const trimmed = value.trim();
      if (trimmed) foundText = trimmed;
      return;
    }
    if (Array.isArray(value)) {
      for (let i = 0; i < value.length && foundText === undefined; i += 1) collect(value[i], depth + 1);
      return;
    }
    if (isRecord(value)) {
      for (let i = 0; i < ERROR_KEYS.length && foundText === undefined; i += 1) {
        const child = value[ERROR_KEYS[i]!];
        if (child !== undefined) collect(child, depth + 1);
      }
    }
  };
  collect(output, 0);
  if (!foundText) return undefined;
  const nl = foundText.indexOf("\n");
  const line = (nl < 0 ? foundText : foundText.slice(0, nl)).trim();
  return line ? line.slice(0, 200) : undefined;
}

function str(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
}

function num(value: unknown): number | undefined {
  return typeof value === "number" && Number.isInteger(value) && value > 0 ? value : undefined;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function parseJSON(text: string | undefined): unknown {
  if (!text) return undefined;
  const i = firstNonWs(text);
  if (i >= text.length) return text;
  const c = text.charCodeAt(i);
  if (
    c !== 123 /* { */ &&
    c !== 91 /* [ */ &&
    c !== 34 /* " */ &&
    c !== 45 /* - */ &&
    (c < 48 || c > 57) &&
    c !== 116 /* t */ &&
    c !== 102 /* f */ &&
    c !== 110 /* n */
  ) {
    return text;
  }
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
}
