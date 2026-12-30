// "Who else is working on these files": acpmux's answer (`_acpmux/who_else`, schema
// `acpmux.who-else.v1`) as a tool call carries it, whichever way the agent asked. The acpmux MCP
// `who_else` tool (Claude's `mcp__acpmux__who_else`, Codex's `{server, tool, arguments}`, or folded
// into cmux_exec as `acpmux_who_else`) returns it as structured content; `acpmux who-else --json`
// in a shell prints it. Either becomes one card (`WhoElseCard`), never raw JSON in the transcript.
import type { AcpmuxActivity } from "../model";
import { safeHref } from "../replyHref";
import { mcpCall } from "./mcpCalls";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export const WHO_ELSE_SCHEMA = "acpmux.who-else.v1";

export type WhoElseFile = { path: string; edited: boolean; at?: number };

export type WhoElseSession = {
  sessionId: string;
  name: string;
  /// The name to open or message it by: `HOST/NAME` for a peer's session, else its name.
  ref: string;
  title?: string;
  harness: string;
  host?: string;
  status: string;
  live: boolean;
  branch?: string;
  pullRequests: string[];
  agoMs: number;
  filesInCommon: number;
  editedInCommon: number;
  files: WhoElseFile[];
  sameWorktree: boolean;
  sameBranch: boolean;
  topicWords: string[];
};

export type WhoElseAnswer = {
  sessions: WhoElseSession[];
  more: number;
  /// Peers that did not answer in time.
  unreached: string[];
  /// The files the question named (up to 20) and how many in all.
  files: string[];
  fileCount: number;
  topic?: string;
};

export type WhoElseCall = {
  /// Still running: no answer yet.
  pending: boolean;
  answer?: WhoElseAnswer;
};

const TOOL_NAME = /^(?:acpmux[_.]|acpmux__)?who_?else$/i;
const CLI =
  /(?:^|(?:&&|\|\||;)\s*)(?:\w+=\S+\s+)*(?:\S+\/)?acpmux(?:-debug-cli)?\s+(?:--json\s+)?(?:who-?else|overlap)(?:\s|$)/i;

/// The who-else question a tool call asks, with its answer once there, or undefined for any other
/// call. A shell call counts only when it asked for `--json` (a text answer stays shell output).
export function whoElseCall(item: AcpmuxActivity): WhoElseCall | undefined {
  const tool = item.tool;
  if (!tool) return undefined;
  if (!asksWhoElse(tool)) return undefined;
  const pending = tool.status === "pending" || tool.status === "in_progress";
  const answer = findAnswer(parseJSON(tool.output), 0);
  if (!answer && !pending) return undefined;
  return { pending: pending && !answer, answer };
}

function containsAsciiCI(haystack: string, needleLower: string): boolean {
  if (haystack.indexOf(needleLower) >= 0) return true;
  const nLen = needleLower.length;
  const limit = haystack.length - nLen;
  if (limit < 0) return false;
  const first = needleLower.charCodeAt(0);
  for (let i = 0; i <= limit; i += 1) {
    if ((haystack.charCodeAt(i) | 32) !== first) continue;
    let j = 1;
    while (j < nLen && (haystack.charCodeAt(i + j) | 32) === needleLower.charCodeAt(j)) j += 1;
    if (j === nLen) return true;
  }
  return false;
}

function asksWhoElse(tool: Tool): boolean {
  const mcp = mcpCall(tool);
  // Another server's tool of the same name is that server's: its output draws as itself.
  if (mcp) {
    const server = mcp.server.toLowerCase();
    return (server === "acpmux" || server === "cmux") && TOOL_NAME.test(mcp.tool);
  }
  const title = tool.title.trim();
  if (title.length >= 7) {
    const first = title.charCodeAt(0) | 32;
    if ((first === 119 || first === 97) && TOOL_NAME.test(title)) return true;
  }
  const cmd = tool.command;
  if (!cmd || cmd.indexOf("--json") < 0 || !containsAsciiCI(cmd, "acpmux")) return false;
  return CLI.test(cmd) && /--json\b/.test(cmd);
}

/// The answer anywhere in `value`: the object itself, an MCP result's structured content or text
/// block, or a cmux_exec envelope around one. At most a few levels down.
function findAnswer(value: unknown, depth: number): WhoElseAnswer | undefined {
  if (depth > 4 || value === undefined || value === null) return undefined;
  if (typeof value === "string") {
    const trimmed = value.trim();
    return trimmed.startsWith("{") || trimmed.startsWith("[") ? findAnswer(parseJSON(trimmed), depth + 1) : undefined;
  }
  if (Array.isArray(value)) {
    for (const entry of value) {
      const found = findAnswer(entry, depth + 1);
      if (found) return found;
    }
    return undefined;
  }
  if (!isRecord(value)) return undefined;
  if (value.schema === WHO_ELSE_SCHEMA && Array.isArray(value.sessions)) return answerOf(value);
  for (let i = 0; i < WRAPPER_KEYS.length; i += 1) {
    const found = findAnswer(value[WRAPPER_KEYS[i]!], depth + 1);
    if (found) return found;
  }
  return undefined;
}

const WRAPPER_KEYS = ["structuredContent", "result", "value", "content", "text", "output"] as const;
const PULL_NUMBER_RE = /\/pull\/(\d+)/;

function answerOf(raw: Record<string, unknown>): WhoElseAnswer {
  const query = isRecord(raw.query) ? raw.query : {};
  const rawSessions = raw.sessions as unknown[];
  const sessions: WhoElseSession[] = [];
  for (let i = 0; i < rawSessions.length; i += 1) {
    const entry = rawSessions[i];
    if (isRecord(entry)) sessions.push(sessionOf(entry));
  }
  const unreached: string[] = [];
  if (Array.isArray(raw.unreached)) {
    for (let i = 0; i < raw.unreached.length; i += 1) {
      const u = raw.unreached[i];
      if (isRecord(u) && typeof u.host === "string" && u.host) unreached.push(u.host);
    }
  }
  return {
    sessions,
    more: num(raw.more),
    unreached,
    files: strings(query.files),
    fileCount: num(query.fileCount),
    topic: str(query.topic),
  };
}

function sessionOf(raw: Record<string, unknown>): WhoElseSession {
  const name = str(raw.name) ?? str(raw.sessionId) ?? "";
  const rawPulls = strings(raw.pullRequests);
  const pullRequests: string[] = [];
  for (let i = 0; i < rawPulls.length; i += 1) {
    const href = safeHref(rawPulls[i]!);
    if (href?.startsWith("https://")) pullRequests.push(href);
  }
  const files: WhoElseSession["files"] = [];
  if (Array.isArray(raw.files)) {
    for (let i = 0; i < raw.files.length; i += 1) {
      const f = raw.files[i];
      if (!isRecord(f)) continue;
      const path = str(f.path);
      if (path) files.push({ path, edited: f.edited === true, at: typeof f.at === "number" ? f.at : undefined });
    }
  }
  return {
    sessionId: str(raw.sessionId) ?? "",
    name,
    ref: str(raw.ref) ?? name,
    title: str(raw.title),
    harness: str(raw.harness) ?? "",
    host: str(raw.host),
    status: str(raw.status) ?? "",
    live: raw.live === true,
    branch: str(raw.branch),
    // Tool output is untrusted: a link is drawn only to an https URL (`safeHref`), never `javascript:`.
    pullRequests,
    agoMs: num(raw.agoMs),
    filesInCommon: num(raw.filesInCommon),
    editedInCommon: num(raw.editedInCommon),
    files,
    sameWorktree: raw.sameWorktree === true,
    sameBranch: raw.sameBranch === true,
    topicWords: strings(raw.topicWords),
  };
}

/// `#123` for a pull request URL, else the URL's last part.
export function pullLabel(url: string): string {
  const number = PULL_NUMBER_RE.exec(url)?.[1];
  if (number) return `#${number}`;
  const slash = url.lastIndexOf("/");
  return slash >= 0 ? url.slice(slash + 1) : url;
}

function str(value: unknown): string | undefined {
  return typeof value === "string" && value.trim() ? value : undefined;
}

function num(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) ? value : 0;
}

function strings(value: unknown): string[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const out: string[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const v = value[i];
    if (typeof v === "string") out.push(v);
  }
  return out;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function parseJSON(text: string | undefined): unknown {
  if (!text) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
}
