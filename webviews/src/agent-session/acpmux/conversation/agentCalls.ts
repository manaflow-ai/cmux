// A Claude Code Task or Agent call that no subagent record claimed, read as the subagent it ran: its
// kind (`subagent_type`), what it was asked to do (`description`), the prompt it got and the report
// it gave back. acpmux's own Claude driver sends a subagent before its call (claude_stdio/inbound.rs),
// which the subagent fold draws as its group row and drops the call; a chat acpmux adopted replays
// its past calls without one (adopt_tools.rs), as ACP kind `think` titled "Agent: …", and those
// drew as a plain tool row with the prompt nowhere and the report as raw text (AgentCallCard.tsx).
import type { AcpmuxActivity } from "../model";
import { canonicalCall } from "../toolNames";
import { DEFAULT_SESSION, viewChat } from "./transcriptDisclosureModel";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type AgentCall = {
  /// The kind of agent, as Claude names it (`Explore`, `general-purpose`, a user agent).
  type?: string;
  /// Its few words of what it does ("Find the parser"), else the prompt's first line.
  description: string;
  prompt?: string;
  /// Its final report, without Claude Code's trailer (`agentId: …`, `<usage>…</usage>`).
  report?: string;
  running: boolean;
  failed: boolean;
  /// How long it ran and what it used, from the result's `<usage>` when it carries one.
  durationMs?: number;
  toolUses?: number;
  tokens?: number;
};

/// `tool` as a Claude subagent call, or undefined for any other call. It needs the call's input:
/// a `prompt`, and a `subagent_type` or a title that names a subagent tool. A Workflow or
/// SendMessage call has no prompt, so never reads as one.
export function agentCall(tool: Tool): AgentCall | undefined {
  if (tool.command || (tool.kind !== undefined && tool.kind !== "think" && tool.kind !== "other")) return undefined;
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
  return {
    ...(type ? { type } : {}),
    description: text(input.description) ?? firstLine(prompt),
    prompt,
    ...(split?.report ? { report: split.report } : {}),
    running,
    failed,
    ...split?.usage,
  };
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
const USAGE_BLOCK = /<usage>([\s\S]*?)<\/usage>/u;
const TRAILING_USAGE_BLOCK = /<usage>[\s\S]*?<\/usage>\s*$/u;
const USAGE_DURATION_MS = /\bduration_ms:\s*(\d+)/u;
const USAGE_TOOL_USES = /\btool_uses:\s*(\d+)/u;
const USAGE_TOTAL_TOKENS = /\btotal_tokens:\s*(\d+)/u;

export function splitReport(output: string): {
  report?: string;
  usage: Pick<AgentCall, "durationMs" | "toolUses" | "tokens">;
} {
  const usage: Pick<AgentCall, "durationMs" | "toolUses" | "tokens"> = {};
  let body = output;
  if (output.includes("<usage>")) {
    const block = USAGE_BLOCK.exec(output);
    if (block) {
      const inner = block[1]!;
      const durationMs = USAGE_DURATION_MS.exec(inner)?.[1];
      const toolUses = USAGE_TOOL_USES.exec(inner)?.[1];
      const tokens = USAGE_TOTAL_TOKENS.exec(inner)?.[1];
      if (durationMs !== undefined) usage.durationMs = Number(durationMs);
      if (toolUses !== undefined) usage.toolUses = Number(toolUses);
      if (tokens !== undefined) usage.tokens = Number(tokens);
    }
    body = output.replace(TRAILING_USAGE_BLOCK, "");
  }
  // Only the trailing lines are the trailer: a report that itself says `agentId: …` keeps it.
  let end = body.length;
  while (end > 0) {
    const nl = body.lastIndexOf("\n", end - 1);
    const lineStart = nl < 0 ? 0 : nl + 1;
    const line = body.slice(lineStart, end);
    if (line.trim() && !TRAILER.test(line)) break;
    end = nl < 0 ? 0 : nl;
  }
  const report = body.slice(0, end).trim();
  return { ...(report ? { report } : {}), usage };
}

const TRAILER = /^\s*(?:agentId|worktreePath|worktreeBranch):\s/u;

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
  try {
    const value: unknown = JSON.parse(summary);
    return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}

const text = (value: unknown) => {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
};

const firstLine = (value: string) => {
  const nl = value.indexOf("\n");
  const head = nl < 0 ? value : value.slice(0, nl);
  return head.replace(/^#+\s*/u, "").trim();
};
