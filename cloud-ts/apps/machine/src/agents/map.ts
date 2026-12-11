import type { ChatEvent, PromptPart, QuestionField, SlashCommand, ToolContent, ToolLocation, ToolStatus, Usage } from "@cloud-ts/protocol";

// ACP -> chat events. The rule: nothing an adapter sends is dropped. Fields a chat event has
// a slot for are mapped; the rest of the update (unknown keys, `_meta`) rides in `raw`; an
// update kind with no mapping becomes `{ t: "raw" }` whole.
//
// Checked against claude-agent-acp 0.114 and codex-acp 2.12 (what they send for text, thought,
// tool calls with diffs and terminal output, plans, commands, usage, session info), and
// against the ACP schema for the rest.

export type Json = Record<string, unknown>;
type ToolEvent = Extract<ChatEvent, { t: "tool" }>;

const obj = (v: unknown): Json | undefined => (v && typeof v === "object" && !Array.isArray(v) ? (v as Json) : undefined);
const str = (v: unknown): string | undefined => (typeof v === "string" ? v : undefined);
const num = (v: unknown): number | undefined => (typeof v === "number" ? v : undefined);

/** The keys of `u` not in `known`, or undefined when there are none. */
function leftover(u: Json, known: string[]): Json | undefined {
  const out: Json = {};
  let any = false;
  for (const [k, v] of Object.entries(u)) {
    if (known.includes(k) || v === undefined || v === null) continue;
    if (k === "_meta" && obj(v) && Object.keys(v as Json).length === 0) continue;
    out[k] = v;
    any = true;
  }
  return any ? out : undefined;
}

/** `_meta` without the keys that were mapped to fields. */
function metaRest(meta: Json | undefined, drop: string[], dropClaude: string[] = []): Json | undefined {
  if (!meta) return undefined;
  const out: Json = {};
  for (const [k, v] of Object.entries(meta)) {
    if (drop.includes(k)) continue;
    if (k === "claudeCode" && obj(v)) {
      const cc: Json = {};
      for (const [ck, cv] of Object.entries(v as Json)) if (!dropClaude.includes(ck)) cc[ck] = cv;
      if (Object.keys(cc).length) out[k] = cc;
      continue;
    }
    out[k] = v;
  }
  return Object.keys(out).length ? out : undefined;
}

/** The subagent run an update belongs to: the tool call id of the Task/Agent call that started it. */
function parentOf(meta: Json | undefined): string | undefined {
  return str(obj(meta?.claudeCode)?.parentToolUseId) ?? str(meta?.parentToolCallId) ?? str(obj(meta?.codex)?.parentToolCallId);
}

export function toolStatus(s: unknown, prev: ToolStatus = "pending"): ToolStatus {
  return s === "completed" ? "done" : s === "failed" ? "failed" : s === "in_progress" ? "running" : s === "pending" ? "pending" : prev;
}

/** One ACP content block as tool content. */
function block(c: unknown): ToolContent {
  const o = obj(c);
  if (o?.type === "text") return { type: "text", text: String(o.text ?? "") };
  if (o?.type === "image" && typeof o.data === "string") return { type: "image", mimeType: String(o.mimeType ?? "image/png"), data: o.data };
  if (o?.type === "resource") {
    const r = obj(o.resource);
    if (typeof r?.text === "string") return { type: "text", text: r.text };
  }
  return { type: "other", raw: c };
}

export function toolContent(list: unknown): ToolContent[] | undefined {
  if (!Array.isArray(list)) return undefined;
  return list.map((c): ToolContent => {
    const o = obj(c);
    if (o?.type === "content") return block(o.content);
    if (o?.type === "diff") return { type: "diff", path: String(o.path ?? ""), oldText: typeof o.oldText === "string" ? o.oldText : null, newText: String(o.newText ?? "") };
    if (o?.type === "terminal") return { type: "terminal", terminalId: String(o.terminalId ?? "") };
    return { type: "other", raw: c };
  });
}

export function toolLocations(list: unknown): ToolLocation[] | undefined {
  if (!Array.isArray(list)) return undefined;
  return list.map((l) => {
    const o = obj(l) ?? {};
    const line = num(o.line);
    return line === undefined ? { path: String(o.path ?? "") } : { path: String(o.path ?? ""), line };
  });
}

export function slashCommands(list: unknown): SlashCommand[] {
  if (!Array.isArray(list)) return [];
  return list.map((c) => {
    const o = obj(c) ?? {};
    const out: SlashCommand = { name: String(o.name ?? "") };
    if (typeof o.description === "string") out.description = o.description;
    const hint = str(obj(o.input)?.hint);
    if (hint) out.hint = hint;
    return out;
  });
}

/** A prompt as ACP content blocks. Images are left out (and reported) when the harness takes none. */
export function toAcpPrompt(text: string, content: PromptPart[] | undefined, caps: { images?: boolean; embeddedContext?: boolean }): { blocks: Json[]; dropped: string[] } {
  const blocks: Json[] = [];
  const dropped: string[] = [];
  const parts: PromptPart[] = content?.length ? content : [{ type: "text", text }];
  if (content?.length && text && !content.some((p) => p.type === "text")) parts.unshift({ type: "text", text });
  for (const p of parts) {
    if (p.type === "text") blocks.push({ type: "text", text: p.text });
    else if (p.type === "image") {
      if (caps.images) blocks.push({ type: "image", mimeType: p.mimeType, data: p.data, ...(p.uri ? { uri: p.uri } : {}) });
      else dropped.push("an image");
    } else {
      const uri = p.uri ?? `file:///${encodeURIComponent(p.name)}`;
      if (typeof p.text === "string") {
        if (caps.embeddedContext) blocks.push({ type: "resource", resource: { uri, text: p.text, ...(p.mimeType ? { mimeType: p.mimeType } : {}) } });
        else blocks.push({ type: "text", text: `<file name=${JSON.stringify(p.name)}>\n${p.text}\n</file>` });
      } else if (typeof p.data === "string") {
        if (caps.embeddedContext) blocks.push({ type: "resource", resource: { uri, blob: p.data, ...(p.mimeType ? { mimeType: p.mimeType } : {}) } });
        else dropped.push(`the file ${p.name}`);
      } else blocks.push({ type: "resource_link", uri, name: p.name, ...(p.mimeType ? { mimeType: p.mimeType } : {}) });
    }
  }
  return { blocks, dropped };
}

/** An ACP form elicitation's schema as question fields. */
export function questionFields(schema: unknown): QuestionField[] {
  const s = obj(schema);
  const props = obj(s?.properties) ?? {};
  const required = Array.isArray(s?.required) ? (s.required as unknown[]).map(String) : [];
  const opts = (list: unknown): QuestionField["options"] =>
    Array.isArray(list)
      ? list.map((o) => {
          const e = obj(o) ?? {};
          const value = String(e.const ?? e.value ?? "");
          const out: NonNullable<QuestionField["options"]>[number] = { value, label: String(e.title ?? value) };
          if (typeof e.description === "string") out.description = e.description;
          return out;
        })
      : undefined;
  return Object.entries(props).map(([key, v]) => {
    const p = obj(v) ?? {};
    const f: QuestionField = { key, kind: "text" };
    if (typeof p.title === "string") f.title = p.title;
    if (typeof p.description === "string") f.description = p.description;
    if (required.includes(key)) f.required = true;
    const items = obj(p.items);
    if (p.type === "array" && items) {
      f.kind = "multiselect";
      f.options = opts(items.anyOf ?? items.oneOf) ?? (Array.isArray(items.enum) ? (items.enum as unknown[]).map((e) => ({ value: String(e), label: String(e) })) : []);
    } else if (Array.isArray(p.oneOf) || Array.isArray(p.anyOf)) {
      f.kind = "select";
      f.options = opts(p.oneOf ?? p.anyOf);
    } else if (Array.isArray(p.enum)) {
      f.kind = "select";
      const names = Array.isArray(p.enumNames) ? (p.enumNames as unknown[]) : [];
      f.options = (p.enum as unknown[]).map((e, i) => ({ value: String(e), label: String(names[i] ?? e) }));
    } else if (p.type === "boolean") f.kind = "boolean";
    else if (p.type === "number" || p.type === "integer") f.kind = "number";
    return f;
  });
}

/** Token counts of a finished turn, from a `session/prompt` result. */
export function turnUsage(result: Json): Usage | undefined {
  const u = obj(result.usage);
  if (!u) return undefined;
  const turn: NonNullable<Usage["turn"]> = {};
  const set = (k: keyof NonNullable<Usage["turn"]>, v: unknown) => {
    if (typeof v === "number") turn[k] = v;
  };
  set("input", u.inputTokens);
  set("output", u.outputTokens);
  set("cachedRead", u.cachedReadTokens);
  set("cachedWrite", u.cachedWriteTokens);
  set("reasoning", u.thoughtTokens ?? u.reasoningTokens);
  set("total", u.totalTokens);
  return { turn };
}

/**
 * Maps one session's ACP updates to chat events. It keeps each tool call's state, so every
 * `tool` event is the call's full current state: an ACP `tool_call_update` carries only what
 * changed, and a client (or the log's compaction) would otherwise have to replay them all.
 */
export class UpdateMapper {
  private tools = new Map<string, ToolEvent>();

  /** Forget tool state (a new process replays nothing we still need). */
  reset() {
    this.tools.clear();
  }

  map(u: Json | undefined): ChatEvent[] {
    if (!u) return [];
    const meta = obj(u._meta);
    switch (u.sessionUpdate) {
      case "agent_message_chunk":
      case "agent_thought_chunk": {
        const c = obj(u.content);
        const ev: Extract<ChatEvent, { t: "text" | "thinking" }> = {
          t: u.sessionUpdate === "agent_message_chunk" ? "text" : "thinking",
          text: c?.type === "text" ? String(c.text ?? "") : "",
        };
        const parent = parentOf(meta);
        if (parent) ev.parent = parent;
        if (typeof u.messageId === "string") ev.messageId = u.messageId;
        // A non-text block (image, audio, resource) has no slot: keep it whole.
        const rest = leftover({ ...u, _meta: metaRest(meta, [], ["parentToolUseId"]) }, ["sessionUpdate", "messageId", ...(c?.type === "text" ? ["content"] : [])]);
        if (rest) ev.raw = rest;
        return [ev];
      }
      case "tool_call":
      case "tool_call_update":
        return this.tool(u, meta);
      case "plan": {
        const entries = (Array.isArray(u.entries) ? u.entries : []).map((e) => {
          const o = obj(e) ?? {};
          return { content: String(o.content ?? ""), status: String(o.status ?? "pending"), ...(typeof o.priority === "string" ? { priority: o.priority } : {}) };
        });
        const ev: Extract<ChatEvent, { t: "plan" }> = { t: "plan", entries };
        const parent = parentOf(meta);
        if (parent) ev.parent = parent;
        const rest = leftover({ ...u, _meta: metaRest(meta, [], ["parentToolUseId"]) }, ["sessionUpdate", "entries"]);
        if (rest) ev.raw = rest;
        return [ev];
      }
      case "available_commands_update":
        return [{ t: "commands", commands: slashCommands(u.availableCommands) }];
      case "usage_update": {
        const usage: Usage = {};
        if (typeof u.used === "number") usage.used = u.used;
        if (typeof u.size === "number") usage.size = u.size;
        const cost = obj(u.cost);
        if (cost && typeof cost.amount === "number") usage.cost = { amount: cost.amount, currency: String(cost.currency ?? "USD") };
        const model = str(meta?.["_claude/model"]) ?? str(meta?.model);
        if (model) usage.model = model;
        const rest = leftover({ ...u, _meta: metaRest(meta, ["_claude/model"]) }, ["sessionUpdate", "used", "size", "cost"]);
        return [rest ? { t: "usage", usage, raw: rest } : { t: "usage", usage }];
      }
      case "session_info_update": {
        const ev: Extract<ChatEvent, { t: "info" }> = { t: "info" };
        if (typeof u.title === "string") ev.title = u.title;
        const rest = leftover(u, ["sessionUpdate", "title"]);
        if (rest) ev.raw = rest;
        return [ev];
      }
      default:
        // current_mode_update and config_option_update are session state: the session turns
        // them into `config` events. Anything else is kept whole.
        if (u.sessionUpdate === "current_mode_update" || u.sessionUpdate === "config_option_update") return [];
        return [{ t: "raw", kind: String(u.sessionUpdate ?? "session/update"), data: u }];
    }
  }

  private tool(u: Json, meta: Json | undefined): ChatEvent[] {
    const id = String(u.toolCallId);
    const prev = this.tools.get(id);
    const ev: ToolEvent = prev ? { ...prev } : { t: "tool", id, title: "", status: "pending" };
    if (typeof u.title === "string" && u.title) ev.title = u.title;
    ev.status = toolStatus(u.status, ev.status);
    if (typeof u.kind === "string") ev.kind = u.kind;
    const name = str(u.name) ?? str(obj(meta?.claudeCode)?.toolName);
    if (name) ev.name = name;
    // ACP: a present `content` / `locations` replaces the collection.
    const content = toolContent(u.content);
    if (content) ev.content = content;
    const locations = toolLocations(u.locations);
    if (locations) ev.locations = locations;
    if (u.rawInput !== undefined && u.rawInput !== null) ev.input = u.rawInput;
    if (u.rawOutput !== undefined && u.rawOutput !== null) ev.output = u.rawOutput;
    const parent = parentOf(meta);
    if (parent) ev.parent = parent;

    const out: ChatEvent[] = [];
    // claude-agent-acp streams a command's output in `_meta` (terminal_output / terminal_exit)
    // when the client says it shows terminal output.
    const termOut = obj(meta?.terminal_output);
    const termExit = obj(meta?.terminal_exit);
    if (termExit) ev.exit = { code: typeof termExit.exit_code === "number" ? termExit.exit_code : null, signal: str(termExit.signal) ?? null };
    const rest = leftover({ ...u, _meta: metaRest(meta, ["terminal_output", "terminal_exit", "terminal_info"], ["toolName", "parentToolUseId"]) }, [
      "sessionUpdate",
      "toolCallId",
      "title",
      "status",
      "kind",
      "name",
      "content",
      "locations",
      "rawInput",
      "rawOutput",
    ]);
    if (rest) ev.raw = mergeRaw(obj(ev.raw), rest);
    this.tools.set(id, ev);
    // An update that only carries terminal output changes nothing else: send just the delta.
    const onlyOutput = !!termOut && !!prev && Object.keys(u).every((k) => ["sessionUpdate", "toolCallId", "_meta"].includes(k)) && !termExit && !rest;
    if (!onlyOutput) out.push(ev);
    if (termOut && typeof termOut.data === "string") {
      const o: Extract<ChatEvent, { t: "tool_output" }> = { t: "tool_output", id, data: termOut.data };
      const tid = str(termOut.terminal_id);
      if (tid) o.terminalId = tid;
      out.push(o);
    }
    return out;
  }
}

/** Later leftovers win key by key; `_meta` (and `_meta.claudeCode`) merge one level down. */
function mergeRaw(a: Json | undefined, b: Json): Json {
  if (!a) return b;
  const out: Json = { ...a, ...b };
  const am = obj(a._meta);
  const bm = obj(b._meta);
  if (am && bm) {
    const m: Json = { ...am, ...bm };
    const ac = obj(am.claudeCode);
    const bc = obj(bm.claudeCode);
    if (ac && bc) m.claudeCode = { ...ac, ...bc };
    out._meta = m;
  }
  return out;
}

/** Stateless mapping of one update (the first event). Kept for callers of the old API. */
export function mapUpdate(u: Json | undefined): ChatEvent | null {
  return new UpdateMapper().map(u)[0] ?? null;
}
