// A tool call's input as the opened call draws it (ToolDetail.tsx): one labeled field per argument,
// each value as the text it draws, so Find (chatFind.ts) reads what the fields show.
import { parseToolInputObject } from "../toolInputCache";
import { cleanText, prettyValue } from "./mcpCalls";
import { losesNumbers } from "./toolResult";

/// One argument of a call: its key, and its value as text (a string as it came, any other value
/// as the indented JSON prettyValue prints) with how to draw it.
export type InputField = { key: string; text: string; look: "prose" | "markdown" | "tree" | "value" };

/// Lines that only Markdown draws differently from plain prose: a heading, a list, a fence, a
/// quote, a table or a link, in a value of several lines.
const MARKDOWN = /^(#{1,6} |[-*+] |\d+[.)] |```|> |\|.*\|)|\[[^\]\n]+\]\([^)\s]+\)/m;

/// Marks Markdown draws on one line: bold, inline code or a link.
const INLINE_MARKDOWN = /\*\*[^*\n]+\*\*|`[^`\n]+`|\[[^\]\n]+\]\([^)\s]+\)/;

/// Calls that change files: an edit keeps its diff or its output body, never input fields, even
/// when it carries no diff (a failed or diff-less edit).
const FILE_KINDS = new Set(["edit", "delete", "move", "fileChange"]);

/// Whether a non-MCP call opens to input fields over its output (ToolRow.tsx), which Find reads the
/// same way (chatFind.ts): not a shell, not a file change, not a hook's refusal, with output to show.
export function opensToFields(
  tool: { kind?: string; command?: string; diffs?: readonly unknown[] },
  failure: { kind: string } | undefined,
): boolean {
  if (tool.kind === "execute" && tool.command) return false;
  if (tool.diffs?.length || FILE_KINDS.has(tool.kind ?? "")) return false;
  return failure?.kind !== "hook";
}

/// The fields of a call's input, in the order the harness sent them, or nil when the input is not
/// an object with at least one argument (the caller then shows it as it came).
function isEmptyObject(value: object): boolean {
  if (Array.isArray(value)) return value.length === 0;
  for (const key in value) {
    if (Object.hasOwn(value, key)) return false;
  }
  return true;
}

function shortScalarList(value: unknown[]): string | undefined {
  const len = value.length;
  if (len === 0) return undefined;
  let total = 0;
  let needsClean = false;
  for (let i = 0; i < len; i += 1) {
    const entry = value[i];
    if (typeof entry === "string") {
      if (entry.includes("\n")) return undefined;
      total += entry.length + (i > 0 ? 2 : 0);
      if (!needsClean && entry.includes("</")) needsClean = true;
    } else if (typeof entry === "number" || typeof entry === "boolean") {
      total += String(entry).length + (i > 0 ? 2 : 0);
    } else {
      return undefined;
    }
    if (total > 120) return undefined;
  }
  if (!needsClean) return (value as (string | number | boolean)[]).join(", ");
  let out = "";
  for (let i = 0; i < len; i += 1) {
    if (i > 0) out += ", ";
    const entry = value[i];
    out += typeof entry === "string" ? cleanText(entry) : String(entry);
  }
  return out;
}

export function inputFields(args: unknown, source?: string): InputField[] | undefined {
  const input = typeof args === "string" ? parseObject(args) : args;
  if (!isRecord(input)) return undefined;
  // A value holding a number a double would change (a 64-bit ID) shows as the agent spelled it,
  // never parsed and rounded (toolResult.ts losesNumbers).
  const raw = source ?? (typeof args === "string" ? args : undefined);
  const exact = raw && losesNumbers(raw) ? rawMembers(raw) : undefined;
  const fields: InputField[] = [];
  for (const key in input) {
    if (!Object.hasOwn(input, key)) continue;
    const value = input[key];
    if (value === undefined) continue;
    const spelled = exact?.get(key);
    if (spelled !== undefined && losesNumbers(spelled)) {
      fields.push({ key, text: exactPretty(spelled), look: typeof value === "object" ? "tree" : "value" });
      continue;
    }
    // An empty argument is still one the agent passed: it shows as the JSON it is, so the opened
    // call names every argument (generic calls have no Raw to fall back on).
    if (value === null || value === "" || (typeof value === "object" && isEmptyObject(value))) {
      const emptyJson = value === null ? "null" : value === "" ? '""' : Array.isArray(value) ? "[]" : "{}";
      fields.push({ key, text: emptyJson, look: "value" });
    } else if (typeof value === "string") {
      // Without the context a host injects into it (`<system-reminder>`), as the request reads.
      const cleaned = cleanText(value);
      const text = cleaned.length > 0 && cleaned.charCodeAt(cleaned.length - 1) === 10 ? cleaned.slice(0, -1) : cleaned;
      if (!text.trim()) continue;
      fields.push({
        key,
        text,
        look: (text.includes("\n") && MARKDOWN.test(text)) || INLINE_MARKDOWN.test(text) ? "markdown" : "prose",
      });
    } else if (Array.isArray(value)) {
      const list = shortScalarList(value);
      if (list !== undefined) {
        // A short list of words or numbers reads as one line ("bug, frontend"), not a bracketed tree.
        fields.push({ key, text: list, look: "prose" });
      } else {
        const text = prettyValue(value);
        if (text) fields.push({ key, text, look: "tree" });
      }
    } else if (typeof value === "object") {
      const text = prettyValue(value);
      if (text) fields.push({ key, text, look: "tree" });
    } else {
      fields.push({ key, text: String(value), look: "value" });
    }
  }
  return fields.length ? fields : undefined;
}

/// The raw JSON text of a call's arguments: the whole input, or a Codex MCP envelope's `arguments`
/// (mcpCalls.ts mcpCall), so a caller can show them as spelled.
export function argsSource(tool: { title: string; inputSummary?: string }): string | undefined {
  const input = tool.inputSummary;
  if (!input || tool.title.trim().startsWith("mcp__")) return input;
  if (!input.includes("arguments") && !input.includes("\\u")) return input;
  return rawMembers(input)?.get("arguments") ?? input;
}

/// The request as the MCP Raw view and Find show it: pretty, or as it came when parsing it would
/// round a number.
export function requestText(args: unknown, source: string | undefined): string | undefined {
  if (source && losesNumbers(source) && parseJSONText(source) !== undefined) return exactPretty(source);
  return prettyValue(args);
}

/// One JSON token: a string, a number, a literal, or one punctuation mark.
const TOKEN = /"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null|[{}[\],:]/g;
const INDENTS = ["\n", "\n  ", "\n    ", "\n      ", "\n        ", "\n          ", "\n            "];
const indentLine = (depth: number) =>
  depth <= 0 ? "\n" : depth < INDENTS.length ? INDENTS[depth]! : `\n${"  ".repeat(depth)}`;

/// Valid JSON `text` indented as `JSON.stringify(value, null, 2)` indents it, each number as it is
/// spelled (never parsed and rounded) and each string without the context a host injects into it
/// (mcpCalls.ts cleanText), as prettyValue prints the rest.
export function exactPretty(text: string): string {
  const tokens = text.match(TOKEN);
  if (!tokens) return "";
  let out = "";
  let depth = 0;
  for (let index = 0; index < tokens.length; index += 1) {
    const token = tokens[index]!;
    const next = tokens[index + 1];
    if (token === "{" || token === "[") {
      const empty = next === (token === "{" ? "}" : "]");
      out += token;
      if (!empty) {
        depth += 1;
        out += indentLine(depth);
      }
    } else if (token === "}" || token === "]") {
      const previous = tokens[index - 1];
      if (previous !== "{" && previous !== "[") {
        depth -= 1;
        out += indentLine(depth);
      }
      out += token;
    } else if (token === ",") out += `,${indentLine(depth)}`;
    else if (token === ":") out += ": ";
    else if (token.charCodeAt(0) === 34) {
      // A key stays as it came; a value loses the injected context, as the fields show it.
      if (next === ":") {
        out += token;
      } else {
        const value = JSON.parse(token) as string;
        const cleaned = cleanText(value);
        out += JSON.stringify(
          cleaned.length > 0 && cleaned.charCodeAt(cleaned.length - 1) === 10 ? cleaned.slice(0, -1) : cleaned,
        );
      }
    } else out += token;
  }
  return out;
}

function parseJSONText(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

/// Each top-level member of a JSON object's text, as it is spelled there, by key; undefined when
/// the text is not one object.
export function rawMembers(text: string): Map<string, string> | undefined {
  const source = text.trim();
  if (!source.startsWith("{")) return undefined;
  if (parseToolInputObject(source) === undefined) return undefined;
  const members = new Map<string, string>();
  const len = source.length;
  let nextBackslash = source.indexOf("\\");
  let depth = 0;
  let start = 1;
  const take = (end: number) => {
    const member = source.slice(start, end);
    const colon = keyEnd(member);
    if (colon > 0) {
      const rawKey = member.slice(0, colon).trim();
      const key =
        rawKey.length >= 2 &&
        rawKey.charCodeAt(0) === 34 &&
        rawKey.charCodeAt(rawKey.length - 1) === 34 &&
        rawKey.indexOf("\\") < 0
          ? rawKey.slice(1, -1)
          : (JSON.parse(rawKey) as string);
      members.set(key, member.slice(colon + 1).trim());
    }
  };
  for (let index = 1; index < len; index += 1) {
    const code = source.charCodeAt(index);
    if (code === 34) {
      const q = source.indexOf('"', index + 1);
      if (q < 0) break;
      if (nextBackslash >= 0 && nextBackslash < index + 1) {
        nextBackslash = source.indexOf("\\", index + 1);
      }
      if (nextBackslash < 0 || nextBackslash > q) {
        index = q;
        continue;
      }
      let j = nextBackslash;
      while (j < len) {
        const c = source.charCodeAt(j);
        if (c === 92) j += 2;
        else if (c === 34) break;
        else j += 1;
      }
      index = j;
    } else if (code === 123 || code === 91) {
      depth += 1;
    } else if ((code === 125 || code === 93) && depth > 0) {
      depth -= 1;
    } else if (depth === 0 && (code === 44 || code === 125)) {
      take(index);
      start = index + 1;
    }
  }
  return members;
}

/// The index of the colon after a member's key string.
function keyEnd(member: string): number {
  for (let index = member.indexOf('"') + 1; index > 0 && index < member.length; index++) {
    if (member[index] === "\\") index++;
    else if (member[index] === '"') return member.indexOf(":", index);
  }
  return -1;
}

const parseObject = parseToolInputObject;

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/// What Find reads of the fields: each value as it draws (a Markdown value as its words, by
/// `plain`); the keys are labels it skips.
export function fieldsText(fields: readonly InputField[], plain: (markdown: string) => string): string {
  let out = "";
  for (let i = 0; i < fields.length; i += 1) {
    const field = fields[i]!;
    const part = field.look === "markdown" ? plain(field.text) : field.text;
    out = i === 0 ? part : `${out}\n${part}`;
  }
  return out;
}
