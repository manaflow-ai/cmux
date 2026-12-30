// A Claude Code subagent call (`Agent` / `Task`) when acpmux recorded it only as a tool call, with
// no subagent record (`subagent_spawn` / `subagent_state`): draw it as a subagent card
// (AgentCallCard.tsx) instead of a raw tool call with JSON input. When a subagent record claims the
// call (subagentFold.ts), it leaves the tool run and draws as a SubagentGroup as before.
import type { AcpmuxActivity } from "../model";
import { createStringLru } from "./jsonParseCache";
import { canonicalCall } from "../toolNames";
import { DEFAULT_SESSION, viewChat } from "./transcriptDisclosureModel";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type AgentCall = {
  /// Subagent kind (`Explore`, `general-purpose`, `Plan`), when the call named one.
  type?: string;
  /// Short label for the row (`description`, else the prompt's first line).
  description: string;
  /// What the subagent was asked.
  prompt: string;
  /// What the subagent replied, once finished, without Claude Code's trailing agentId/usage block.
  report?: string;
  running: boolean;
  failed: boolean;
  /// How long it ran and what it used, from the result's `<usage>` when it carries one.
  durationMs?: number;
  toolUses?: number;
  tokens?: number;
};

type KeptAgentCall = Pick<Tool, "command" | "kind" | "title" | "inputSummary" | "status" | "output"> & {
  call: AgentCall | undefined;
};
const agentCallCache = new WeakMap<Tool, KeptAgentCall>();

/// `tool` as a Claude subagent call, or undefined for any other call. It needs the call's input:
/// a `prompt`, and a `subagent_type` or a title that names a subagent tool. A Workflow or
/// SendMessage call has no prompt, so never reads as one.
export function agentCall(tool: Tool): AgentCall | undefined {
  if (tool.command || (tool.kind !== undefined && tool.kind !== "think" && tool.kind !== "other")) return undefined;
  const kept = agentCallCache.get(tool);
  if (
    kept &&
    kept.command === tool.command &&
    kept.kind === tool.kind &&
    kept.title === tool.title &&
    kept.inputSummary === tool.inputSummary &&
    kept.status === tool.status &&
    kept.output === tool.output
  ) {
    return kept.call;
  }
  const call = readAgentCall(tool);
  agentCallCache.set(tool, {
    command: tool.command,
    kind: tool.kind,
    title: tool.title,
    inputSummary: tool.inputSummary,
    status: tool.status,
    output: tool.output,
    call,
  });
  return call;
}

function readAgentCall(tool: Tool): AgentCall | undefined {
  const input = parse(tool.inputSummary);
  const prompt = text(input?.prompt);
  if (!input || !prompt) return undefined;
  const type = text(input.subagent_type);
  // A title that names a subagent tool in any harness (toolNames.ts): Claude Code's Task and Agent,
  // opencode's task.
  if (!type && canonicalCall(tool)?.tool !== "task") return undefined;
  const running = tool.status === "pending" || tool.status === "in_progress";
  const failed = tool.status === "failed";
  const split = running ? undefined : splitReport(tool.output ?? "");
  const call: AgentCall = {
    description: text(input.description) ?? firstLine(prompt),
    prompt,
    running,
    failed,
    ...split?.usage,
  };
  if (type) call.type = type;
  if (split?.report) call.report = split.report;
  return call;
}

/// The subagent a Claude Agent call ran, as acpmux names it: `<chat>/<call id>`, the id its lines and
/// its own transcript go by (claude_stdio/subagent_route.rs). Its card opens it in the subagent pane,
/// as every other mention of a subagent does (Leo, 2026-12-14: "still cant see subagent
/// transcripts............."). `session` is the transcript's disclosure session: the chat, a
/// subagent's view of it (`<chat>:subagent:<id>`) or its replay. None outside a chat's transcript.
export function agentCallSubagent(session: string | undefined, callId: string): string | undefined {
  const chat = session === DEFAULT_SESSION ? undefined : viewChat(session);
  return chat && callId ? `${chat}/${callId}` : undefined;
}

/// Claude Code's Agent result: the report, then a trailer of its own (the agentId a SendMessage
/// names, the worktree it used, and a `<usage>` block). The trailer is never the report.
const USAGE_DURATION_MS = /\bduration_ms:\s*(\d+)/u;
const USAGE_TOOL_USES = /\btool_uses:\s*(\d+)/u;
const USAGE_TOTAL_TOKENS = /\btotal_tokens:\s*(\d+)/u;
const HEADING_LEAD_RE = /^#+\s*/u;
const WS_RE = /\s/u;

function isWsChar(str: string, idx: number): boolean {
  const c = str.charCodeAt(idx);
  if (c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12) return true;
  return c >= 160 && WS_RE.test(str[idx]!);
}

function matchesTrailerLine(body: string, p: number, end: number): boolean {
  const c = body.charCodeAt(p);
  if (c === 97 /* a */) {
    return p + 8 < end && body.startsWith("agentId:", p) && isWsChar(body, p + 8);
  }
  if (c === 119 /* w */) {
    if (p + 13 < end && body.startsWith("worktreePath:", p) && isWsChar(body, p + 13)) return true;
    return p + 15 < end && body.startsWith("worktreeBranch:", p) && isWsChar(body, p + 15);
  }
  return false;
}

export function splitReport(output: string): {
  report?: string;
  usage: Pick<AgentCall, "durationMs" | "toolUses" | "tokens">;
} {
  const usage: Pick<AgentCall, "durationMs" | "toolUses" | "tokens"> = {};
  let body = output;
  const open = output.indexOf("<usage>");
  if (open >= 0) {
    const close = output.indexOf("</usage>", open + 7);
    if (close >= 0) {
      const inner = output.slice(open + 7, close);
      const durationMs = USAGE_DURATION_MS.exec(inner)?.[1];
      const toolUses = USAGE_TOOL_USES.exec(inner)?.[1];
      const tokens = USAGE_TOTAL_TOKENS.exec(inner)?.[1];
      if (durationMs !== undefined) usage.durationMs = Number(durationMs);
      if (toolUses !== undefined) usage.toolUses = Number(toolUses);
      if (tokens !== undefined) usage.tokens = Number(tokens);
      // Exact equivalent of `output.replace(/<usage>[\s\S]*?<\/usage>\s*$/u, "")`.
      let tailEnd = output.length;
      while (tailEnd > close && isWsChar(output, tailEnd - 1)) tailEnd -= 1;
      if (tailEnd >= open + 15 && output.startsWith("</usage>", tailEnd - 8)) {
        body = output.slice(0, open);
      }
    }
  }
  // Only the trailing lines are the trailer: a report that itself says `agentId: …` keeps it.
  let end = body.length;
  while (end > 0) {
    const nl = body.lastIndexOf("\n", end - 1);
    const lineStart = nl < 0 ? 0 : nl + 1;
    let p = lineStart;
    while (p < end && isWsChar(body, p)) p += 1;
    if (p < end && !matchesTrailerLine(body, p, end)) break;
    end = nl < 0 ? 0 : nl;
  }
  const report = body.slice(0, end).trim();
  return report ? { report, usage } : { usage };
}

const parsedCallInputCache = createStringLru<Record<string, unknown> | undefined>(256);

function parse(summary: string | undefined): Record<string, unknown> | undefined {
  if (!summary) return undefined;
  if (!summary.includes("prompt") && !summary.includes("\\u")) return undefined;
  let i = 0;
  const len = summary.length;
  while (i < len) {
    const c = summary.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 10 && c !== 13) break;
    i += 1;
  }
  if (i >= len || summary.charCodeAt(i) !== 123) return undefined;
  return parsedCallInputCache.getOrCompute(summary, (raw) => {
    try {
      const value: unknown = JSON.parse(raw);
      return value && typeof value === "object" && !Array.isArray(value)
        ? (value as Record<string, unknown>)
        : undefined;
    } catch {
      return undefined;
    }
  });
}

const text = (value: unknown) => {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
};

const firstLine = (value: string) => {
  const nl = value.indexOf("\n");
  const head = nl < 0 ? value : value.slice(0, nl);
  return head.replace(HEADING_LEAD_RE, "").trim();
};
