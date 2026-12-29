// l10n-allow-file: it matches the cmux-subsessions server's own text (subsession_mcp.rs) and shows none.
// Calls to the cmux-subsessions MCP server's tools (acpmux subsession_mcp.rs) that the transcript
// draws as sub-session cards (SubsessionCallCard.tsx) instead of the generic MCP row: a
// `start_session` as the sub-session it started, a `send_message` as the message and how it was
// delivered, a `wait_for_sessions` or `list_sessions` as each sub-session's state and reply. The
// cmux server also serves its tools as its own (`mcp__cmux__subsessions_start_session`,
// cli/mcp/upstream.rs), which read the same. The server answers with a line of
// text for the agent and the same facts as `structuredContent`; a harness hands the pane the text
// (Claude Code) or the whole result (Codex), so both are read. A failed call, a call to its other
// tools, and a result in neither form keep the generic MCP row (McpCallRows.tsx), which shows it.
import type { AcpmuxActivity } from "../model";
import { type SessionWaiting, sessionWaiting } from "../sessionList";
import { mcpCall, type McpCall } from "./mcpCalls";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// When the receiver reads a message (subsession_mcp.rs `sent_text`): in its running turn at its
/// next tool step, queued behind that turn at `position`, or at once in a turn of its own.
export type SubsessionDelivery =
  | { kind: "next_step" }
  | { kind: "queued"; position?: number }
  | { kind: "started" }
  /// Its parent already runs as many sub-sessions as `maxRunning` allows: it starts a turn with
  /// the message once a run slot frees.
  | { kind: "slot" };

/// One sub-session `wait_for_sessions` read: its state then, and its last reply once it finished.
export type SubsessionReply = {
  sessionId: string;
  /// Its short name, else its full name, as the result gives them.
  name?: string;
  state: "working" | "input" | "failed" | "done";
  reply?: string;
  /// What it waited on the person for, when it did (the row's `waitingOn`).
  waiting?: SessionWaiting;
  /// It waits for a run slot (the row's `waitsForSlot`): it has not started.
  slot?: true;
  harness?: string;
};

export type SubsessionCall =
  | {
      tool: "start";
      running: boolean;
      sessionId?: string;
      name?: string;
      /// What it was asked (`prompt`), and the harness and model it runs.
      prompt?: string;
      harness?: string;
      model?: string;
    }
  | { tool: "send"; running: boolean; sessionId: string; text: string; delivery?: SubsessionDelivery }
  /// A wait's or a list's sub-sessions (a list never times out).
  | { tool: "wait" | "list"; running: boolean; timedOut: boolean; sessions: SubsessionReply[] };

/// A row's doing line while its session waits on a question, with the question's first prompt.
const QUESTION_DOING = /^Waiting for the user to answer, in the app: (.+)$/s;
const STARTED_SUBSESSION_RE = /^(?:Started|Created) sub-session (.*?) \(sessionId ([^,\s)]+)/;
const QUEUED_POS_RE = /^Queued behind its running turn \(position (\d+)/;
const SUBSESSIONS_PREFIX = "subsessions_";
const WS_RE = /\s/;

type KeptSubsession = Pick<Tool, "status" | "output"> & {
  call: McpCall;
  result: SubsessionCall | undefined;
};
const subsessionCache = new WeakMap<Tool, KeptSubsession>();

/// The server's tool `call` runs: its own name, or the cmux server's `subsessions_<tool>` for it.
function subsessionTool(call: McpCall): string | undefined {
  if (call.server === "cmux-subsessions" || call.server === "cmux_subsessions") return call.tool;
  if (call.server === "cmux" && call.tool.startsWith(SUBSESSIONS_PREFIX))
    return call.tool.slice(SUBSESSIONS_PREFIX.length);
  return undefined;
}

/// The sub-session card a call draws as, or nil for every other call. `call` is its MCP call, when
/// the caller has it read already.
export function subsessionCall(tool: Tool, call: McpCall | undefined = mcpCall(tool)): SubsessionCall | undefined {
  const name = call && subsessionTool(call);
  if (!name || tool.status === "failed") return undefined;
  const kept = subsessionCache.get(tool);
  if (kept && kept.call === call && kept.status === tool.status && kept.output === tool.output) {
    return kept.result;
  }
  const parsed = readSubsessionCall(tool, call!, name);
  subsessionCache.set(tool, { call: call!, status: tool.status, output: tool.output, result: parsed });
  return parsed;
}

function readSubsessionCall(tool: Tool, call: McpCall, name: string): SubsessionCall | undefined {
  const args = isRecord(call.args) ? call.args : {};
  const running = tool.status === "pending" || tool.status === "in_progress";
  const result = running ? undefined : resultOf(tool.output);
  switch (name) {
    case "start_session": {
      const askedName = text(args.name);
      const prompt = typeof args.prompt === "string" && args.prompt.trim() ? args.prompt : undefined;
      const model = text(args.model);
      const harness = text(result?.value?.harness) ?? text(args.harness);
      if (running) {
        const out: Extract<SubsessionCall, { tool: "start" }> = { tool: "start", running };
        if (askedName) out.name = askedName;
        if (prompt) out.prompt = prompt;
        if (model) out.model = model;
        if (harness) out.harness = harness;
        return out;
      }
      // "Started sub-session tests (sessionId 0199…, depth 1). …", or "Created …" when it waits for a run slot.
      const said = result?.text ? STARTED_SUBSESSION_RE.exec(result.text) : null;
      const sessionId = text(result?.value?.sessionId) ?? said?.[2];
      if (!sessionId) return undefined;
      const resolvedName = text(result?.value?.shortName) ?? text(result?.value?.name) ?? text(said?.[1]) ?? askedName;
      const out: Extract<SubsessionCall, { tool: "start" }> = { tool: "start", running, sessionId };
      if (resolvedName) out.name = resolvedName;
      if (prompt) out.prompt = prompt;
      if (model) out.model = model;
      if (harness) out.harness = harness;
      return out;
    }
    case "send_message": {
      const sessionId = text(args.sessionId);
      if (!sessionId) return undefined;
      const message = typeof args.text === "string" ? args.text : "";
      const delivery = result && deliveryOf(result);
      // An ended call that does not say how it was delivered was refused: the generic row shows why.
      if (!running && !delivery) return undefined;
      const out: Extract<SubsessionCall, { tool: "send" }> = { tool: "send", running, sessionId, text: message };
      if (delivery) out.delivery = delivery;
      return out;
    }
    case "list_sessions":
    case "wait_for_sessions": {
      const kind = name === "wait_for_sessions" ? "wait" : "list";
      if (running || result?.text.trim() === "None of your sub-sessions is running.") {
        return { tool: kind, running, timedOut: false, sessions: [] };
      }
      const rows = result?.value?.sessions;
      if (!Array.isArray(rows)) return undefined;
      const sessions: SubsessionReply[] = [];
      for (let i = 0; i < rows.length; i += 1) {
        const row = rows[i];
        if (!isRecord(row)) return undefined;
        const id = text(row.sessionId);
        if (!id) return undefined;
        const state = rowState(row);
        if (!state) return undefined;
        const rowName = text(row.shortName) ?? text(row.name);
        const reply = text(row.lastReply);
        // A question's first prompt is in the row's doing line (subsession_send.rs `doing`).
        const asked = typeof row.doing === "string" ? QUESTION_DOING.exec(row.doing)?.[1] : undefined;
        const waiting =
          state === "input" ? sessionWaiting({ waitingOn: row.waitingOn, waitingPrompt: asked }) : undefined;
        const harness = text(row.harness);
        const entry: SubsessionReply = { sessionId: id, state };
        if (rowName) entry.name = rowName;
        if (reply) entry.reply = reply;
        if (waiting) entry.waiting = waiting;
        if (harness) entry.harness = harness;
        if (row.waitsForSlot === true) entry.slot = true;
        sessions.push(entry);
      }
      return { tool: kind, running, timedOut: result!.value!.timedOut === true, sessions };
    }
    default:
      return undefined;
  }
}

/// A family row's state (`subsession_row`): its lane, `working`, `input`, `failed`, `lost` or `idle`,
/// else (a session with no lane yet) its status dot or its status, as the session list reads one
/// (subsessionState); nil for a row that says none of them, which the card does not guess at.
function rowState(row: Record<string, unknown>): SubsessionReply["state"] | undefined {
  switch (row.state ?? row.indicator) {
    case "working":
      return "working";
    case "input":
      return "input";
    case "failed":
    case "lost":
      return "failed";
    case "idle":
    case "done":
      return "done";
  }
  if (row.status === "running") return "working";
  if (row.status === "waiting") return "input";
  if (row.status === "idle" || row.status === "done") return "done";
  return undefined;
}

function deliveryOf(result: { value?: Record<string, unknown>; text: string }): SubsessionDelivery | undefined {
  const value = result.value;
  const position = typeof value?.position === "number" ? value.position : undefined;
  switch (value?.delivery) {
    case "next_step":
      return { kind: "next_step" };
    case "queued":
      return position !== undefined ? { kind: "queued", position } : { kind: "queued" };
    case "started":
      return { kind: "started" };
    case "waiting_for_slot":
      return { kind: "slot" };
  }
  // The text alone (subsession_mcp.rs `sent_text`).
  const said = result.text.trim();
  if (said.startsWith("Delivered into its running turn")) return { kind: "next_step" };
  const queued = QUEUED_POS_RE.exec(said);
  if (queued) return { kind: "queued", position: Number(queued[1]) };
  if (said.startsWith("Sent: it started a turn")) return { kind: "started" };
  if (said.startsWith("Queued: it starts a turn with it once a run slot frees")) return { kind: "slot" };
  return undefined;
}

/// A call's result: its structured facts when the pane has them, and its text for the agent.
/// The output is the text (a sentence, or JSON, `wait_for_sessions`' after a line of its own), or
/// the whole MCP result (`{content, structuredContent}`, perhaps under `result`).
function resultOf(output: string | undefined): { value?: Record<string, unknown>; text: string } | undefined {
  if (!output) return undefined;
  const whole = parseJSONObject(output);
  if (whole !== undefined) {
    const result = isRecord(whole.result) ? whole.result : whole;
    const content = Array.isArray(result.content) ? result.content : undefined;
    let said: string | undefined;
    if (content) {
      let textCount = 0;
      let firstText = "";
      let parts: string[] | undefined;
      for (let i = 0; i < content.length; i += 1) {
        const block = content[i];
        if (isRecord(block) && block.type === "text") {
          const piece = String((block as { text?: unknown }).text ?? "");
          if (textCount === 0) firstText = piece;
          else if (textCount === 1) parts = [firstText, piece];
          else parts!.push(piece);
          textCount += 1;
        }
      }
      said = textCount === 0 ? "" : textCount === 1 ? firstText : parts!.join("\n");
    }
    if (isRecord(result.structuredContent)) return { value: result.structuredContent, text: said ?? "" };
    if (said !== undefined) return resultOf(said) ?? { text: said };
    return { value: result, text: output };
  }
  // "Still running after 45 s; …\n{…}".
  const brace = output.indexOf("\n{");
  const after = brace >= 0 ? parseJSONObject(output.slice(brace + 1)) : undefined;
  return after !== undefined ? { value: after, text: output } : { text: output };
}

function text(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
}

function parseJSONObject(src: string): Record<string, unknown> | undefined {
  let i = 0;
  const len = src.length;
  while (i < len) {
    const c = src.charCodeAt(i);
    if (c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12) i += 1;
    else if (c >= 160 && WS_RE.test(src[i]!)) i += 1;
    else break;
  }
  if (i >= len || src.charCodeAt(i) !== 123 /* { */) return undefined;
  try {
    const parsed: unknown = JSON.parse(src);
    return isRecord(parsed) ? parsed : undefined;
  } catch {
    return undefined;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}
