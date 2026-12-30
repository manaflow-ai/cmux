// Dispatch operations are coordination protocol calls, not generic MCP or shell work. Keeping
// their small parser here lets every harness use the same transcript card: Claude's MCP names,
// Codex's `{server, tool, arguments}` envelope, and other ACP clients' plain tool names all feed
// the same metadata shape.
import type { AcpmuxActivity } from "../model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type DispatchKind = "dispatch" | "steer" | "report" | "briefs";

export type DispatchCall = {
  kind: DispatchKind;
  briefId?: string;
  title?: string;
  from?: string;
  to?: string;
  host?: string;
  sessionId?: string;
  status?: string;
  stopCondition?: string;
  text?: string;
  summary?: string;
  count?: number;
  /** A report's link target. It is separate from `briefId` because reports may have their own id. */
  reportBriefId?: string;
};

type RecordValue = Record<string, unknown>;

const EVENT_KIND = /^(dispatch|steer|report|briefs?)$/i;
const EXPLICIT_TOOL =
  /^(?:dispatch|steer|report|briefs?|(?:mcp__)?(?:acpmux|cmux|codex_apps)(?:__|[./:-])(?:agent_)?|agent_)(dispatch|steer|report|briefs(?:[_-]?(?:ls|list))?)(?:\s+call)?$/i;
const CLI_TITLE = /^acpmux(?:-debug-cli)?\s+(dispatch|steer|report|briefs(?:\s+(?:ls|list))?)(?:\s|$)/i;
const CLI_ACTION =
  /(?:^|(?:&&|\|\||;)\s*)(?:\w+=\S+\s+)*(?:\S+\/)?acpmux(?:-debug-cli)?\s+(dispatch|steer|report|briefs(?:\s+(?:ls|list))?)(?:\s|$)/i;

/// Where a dispatch went as its card names it: the target, then its host when that is another name.
export function dispatchDestination(call: DispatchCall): string | undefined {
  const target = call.to ?? call.sessionId ?? call.host;
  return target && call.host && target !== call.host ? `${target} · ${call.host}` : target;
}

/// Each call's reading, by its tool object. A row's tool is a new object when it changes (direct.ts
/// `OrderedRows` keeps an unchanged row's objects), and every pass over the transcript (toolGroups,
/// row heights, Find) asks again for every call of every turn: read once, the cost of a pass no
/// longer grows with the history's calls. null: an ordinary call.
const readCalls = new WeakMap<Tool, DispatchCall | null>();

/// The dispatch operation represented by one ACP activity, or undefined for ordinary MCP calls.
export function dispatchCall(item: AcpmuxActivity): DispatchCall | undefined {
  const tool = item.tool;
  if (!tool) return undefined;
  const known = readCalls.get(tool);
  if (known !== undefined) return known ?? undefined;
  const call = readDispatchCall(tool);
  readCalls.set(tool, call ?? null);
  return call;
}

const PLAIN_TITLE = /^(dispatch|steer|report|briefs?)$/i;
const CODEX_SERVERS: ReadonlySet<string> = new Set(["acpmux", "cmux", "codex_apps", "agent_dispatch"]);
const CODEX_TOOLS: ReadonlySet<string> = new Set(["dispatch", "steer", "report", "briefs", "briefs_ls", "briefs_list"]);
const AGENT_PREFIX_RE = /^agent_/;
const WS_ALL_RE = /\s+/g;
const IDENTITY_FIELDS = ["actor_id", "actorId", "name", "id", "session_id", "session", "harness", "host"] as const;

function startsWithJsonObject(value: string | undefined): boolean {
  if (!value) return false;
  const len = value.length;
  let i = 0;
  while (i < len) {
    const c = value.charCodeAt(i);
    if (c === 123) return true;
    if (c === 32 || c === 9 || c === 10 || c === 13) {
      i += 1;
      continue;
    }
    if (c >= 160) return value.trimStart().charCodeAt(0) === 123;
    return false;
  }
  return false;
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

function mayContainCodexEnvelope(raw: string | undefined): boolean {
  return startsWithJsonObject(raw) && (raw!.indexOf("arguments") >= 0 || raw!.indexOf("\\u") >= 0);
}

function mayContainDispatchEvent(raw: string | undefined): boolean {
  if (!startsWithJsonObject(raw)) return false;
  if (raw!.indexOf("\\u") >= 0) return true;
  return raw!.indexOf("event") >= 0 && raw!.indexOf("kind") >= 0;
}

function readDispatchCall(tool: Tool): DispatchCall | undefined {
  let argsParsed = false;
  let args: unknown;
  const getArgs = () => {
    if (!argsParsed) {
      argsParsed = true;
      args = parseJSON(tool.inputSummary);
    }
    return args;
  };
  let outputParsed = false;
  let output: unknown;
  const getOutput = () => {
    if (!outputParsed) {
      outputParsed = true;
      output = parseJSON(tool.output);
    }
    return output;
  };
  const operation = operationName(tool, getArgs, getOutput);
  if (!operation) return undefined;
  const parsedArgs = getArgs();
  const parsedOutput = getOutput();
  const outputRecords: RecordValue[] = [];
  collectRecords(parsedOutput, outputRecords, 0);
  const values: unknown[] = [parsedArgs, parsedOutput];
  collectRecords(parsedArgs, values as RecordValue[], 0);
  for (const rec of outputRecords) values.push(rec);
  const call: DispatchCall = {
    kind: operation,
    briefId: firstString(values, ["briefId", "brief_id", "id"]),
    title: firstString(values, ["title", "briefTitle", "brief_title", "name"]),
    from: identityString(values, ["from", "sender"]) ?? firstString(values, ["senderId", "sender_id", "agent"]),
    to: identityString(values, ["to", "target", "recipient"]) ?? firstString(values, ["target", "recipient"]),
    host:
      identityField(values, "to", ["host", "hostname", "machine"]) ??
      firstString(values, ["host", "hostname", "machine"]),
    sessionId:
      identityField(values, "to", ["sessionId", "session_id", "session"]) ??
      firstString(values, ["sessionId", "session_id", "session"]),
    status: dispatchStatus(tool, parsedOutput, outputRecords),
    stopCondition: firstString(values, ["stopCondition", "stop_condition"]),
    text:
      firstString(
        values,
        operation === "report"
          ? ["report", "message", "text", "body", "content"]
          : ["brief", "prompt", "text", "body", "content"],
      ) ?? (operation === "report" ? outputSummary(tool.output) : undefined),
    summary: firstString(values, ["summary", "result", "message", "report", "text"]) ?? outputSummary(tool.output),
    reportBriefId: firstString(values, ["briefId", "brief_id", "briefRef", "brief_ref", "id"]),
  };
  // A list call's response usually contains entries but no top-level title. Preserve a compact
  // count in the summary without printing the raw JSON in the transcript.
  if (operation === "briefs" && !call.summary) {
    const entries = Array.isArray(parsedOutput)
      ? parsedOutput
      : isRecord(parsedOutput) && Array.isArray(parsedOutput.briefs)
        ? parsedOutput.briefs
        : undefined;
    if (entries) call.count = entries.length;
  }
  return call;
}

function eventKindOf(value: unknown): string {
  const kind = isRecord(value) && isRecord(value.event) ? value.event.kind : undefined;
  return typeof kind === "string" && EVENT_KIND.test(kind) ? kind : "";
}

function mayMatchExplicitTitle(title: string): boolean {
  if (title.length < 5) return false;
  const c = title.charCodeAt(0) | 32;
  // dispatch, steer, report, brief(s), mcp__, acpmux, cmux, codex_apps, agent_
  return c === 100 || c === 115 || c === 114 || c === 98 || c === 109 || c === 97 || c === 99;
}

function operationName(tool: Tool, getArgs: () => unknown, getOutput: () => unknown): DispatchKind | undefined {
  if (mayContainCodexEnvelope(tool.inputSummary)) {
    const input = getArgs();
    if (isRecord(input) && typeof input.server === "string" && typeof input.tool === "string" && "arguments" in input) {
      const server = input.server.toLowerCase();
      if (!CODEX_SERVERS.has(server)) return undefined;
      const codexTool = input.tool.toLowerCase().replace(AGENT_PREFIX_RE, "");
      if (CODEX_TOOLS.has(codexTool)) {
        return codexTool === "dispatch"
          ? "dispatch"
          : codexTool === "steer"
            ? "steer"
            : codexTool === "report"
              ? "report"
              : "briefs";
      }
    }
  }
  const title = tool.title.trim();
  const maybeTitle = mayMatchExplicitTitle(title);
  const plain = maybeTitle ? PLAIN_TITLE.exec(title)?.[1] : undefined;
  let matched = plain;
  if (!matched) {
    const explicit =
      (maybeTitle ? (EXPLICIT_TOOL.exec(title) ?? CLI_TITLE.exec(title)) : null) ??
      (tool.command && containsAsciiCI(tool.command, "acpmux") ? CLI_ACTION.exec(tool.command) : null);
    matched = explicit?.[1];
  }
  if (!matched) {
    const fromArgs = mayContainDispatchEvent(tool.inputSummary) ? eventKindOf(getArgs()) : "";
    matched = fromArgs || (mayContainDispatchEvent(tool.output) ? eventKindOf(getOutput()) : "");
  }
  const operation = (matched ?? "").toLowerCase().replace(WS_ALL_RE, "");
  if (!operation) return undefined;
  if (operation === "dispatch") return "dispatch";
  if (operation === "steer") return "steer";
  if (operation === "report") return "report";
  return "briefs";
}

function dispatchStatus(tool: Tool, output: unknown, outputRecords: readonly RecordValue[]): string | undefined {
  if (tool.status === "failed" || (tool.exitCode !== undefined && tool.exitCode !== 0)) return "failed";
  if (tool.status === "pending" || tool.status === "in_progress") return "running";
  // Input is a requested transition; prose is the report's content. Only the
  // structured acknowledgement can confirm a brief's lifecycle transition.
  return (
    (isRecord(output) ? firstStringInRecord(output, ["status", "state"]) : undefined) ??
    firstString(outputRecords, ["status", "state"]) ??
    (tool.status || undefined)
  );
}

/// A plain-text output as the report's text, whole: the card's panel scrolls a long one (Leo,
/// ask-486cb2cec3: "why did you guys ellipsis everything with no way to expand
/// WHAT WAS SAID TO SEE"). The line shows only its first line (DispatchCard.tsx `messagePreview`).
function outputSummary(value: string | undefined): string | undefined {
  const text = value?.trim();
  if (!text || text.startsWith("{") || text.startsWith("[")) return undefined;
  return text;
}

/// An object or an array, else undefined: every reader here wants fields, and a call's plain output
/// (a file read, a command's text) is never parsed, so it throws nothing.
function parseJSON(value: string | undefined): unknown {
  const start = value?.trimStart()[0];
  if (value === undefined || (start !== "{" && start !== "[")) return undefined;
  try {
    return JSON.parse(value);
  } catch {
    return undefined;
  }
}

function collectRecords(value: unknown, out: RecordValue[], depth: number): void {
  if (depth > 4 || value === undefined || value === null) return;
  if (Array.isArray(value)) {
    for (const entry of value) collectRecords(entry, out, depth + 1);
    return;
  }
  if (!isRecord(value)) return;
  out.push(value);
  for (const key in value) {
    if (Object.prototype.hasOwnProperty.call(value, key)) collectRecords(value[key], out, depth + 1);
  }
}

function firstStringInRecord(record: RecordValue, keys: readonly string[]): string | undefined {
  for (const key of keys) {
    const found = record[key];
    if (typeof found === "string") {
      const trimmed = found.trim();
      if (trimmed) return trimmed;
    }
  }
  return undefined;
}

function firstString(values: readonly unknown[], keys: readonly string[]): string | undefined {
  for (const value of values) {
    if (!isRecord(value)) continue;
    const found = firstStringInRecord(value, keys);
    if (found) return found;
  }
  return undefined;
}

function identityString(values: readonly unknown[], keys: readonly string[]): string | undefined {
  for (const value of values) {
    if (!isRecord(value)) continue;
    for (const key of keys) {
      const found = value[key];
      if (typeof found === "string") {
        const trimmed = found.trim();
        if (trimmed) return trimmed;
      } else if (isRecord(found)) {
        const identity = firstStringInRecord(found, IDENTITY_FIELDS);
        if (identity) return identity;
      }
    }
  }
  return undefined;
}

function identityField(values: readonly unknown[], key: string, fields: readonly string[]): string | undefined {
  for (const value of values) {
    if (!isRecord(value)) continue;
    const nested = value[key];
    if (!isRecord(nested)) continue;
    const found = firstStringInRecord(nested, fields);
    if (found) return found;
  }
  return undefined;
}

function isRecord(value: unknown): value is RecordValue {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
