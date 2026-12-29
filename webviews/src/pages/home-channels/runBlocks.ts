import type { AcpmuxActivity, AcpmuxRow } from "../../agent-session/acpmux/model";
import type { HomeRun, HomeRunStep } from "./types";
import { stepActivity } from "./runMessages";

/** Consecutive tool steps as one agent-pane activity row; text and thought steps between them. */
export type RunBlock =
  | { kind: "tools"; key: string; row: AcpmuxRow }
  | { kind: "talk"; key: string; step: HomeRunStep }
  | { kind: "thought"; key: string; step: HomeRunStep }
  | { kind: "note"; key: string; step: HomeRunStep };

/** The small presentation model used by Home's grouped tool summary.  Keep this separate from
 * the ACP row model: Home should be able to describe a call without leaking its wire arguments. */
export type HomeToolKind = "command" | "read" | "edit" | "search" | "capture" | "tool";

export interface HomeToolEntry {
  step: HomeRunStep;
  kind: HomeToolKind;
  title: string;
}

export interface HomeToolGroup {
  entries: HomeToolEntry[];
  summary: string;
}

const LOADED_TOOL_NAMES = /(?:tool[_-]?search|load(?:ed)?[_-]?tools?|list[_-]?tools?)/i;
const WAITING_TEXT = /^(?:waiting|queued|loading)(?:[.\s…]*)$/i;
const JSON_OBJECT_RE = /^\{.*\}$/;
const CAMEL_BOUNDARY_RE = /([a-z])([A-Z])/g;
const NON_ALNUM_RE = /[^a-z0-9]+/;
const COMMAND_WORDS = new Set(["shell", "bash", "zsh", "fish", "sh", "command", "terminal", "exec", "execute", "run"]);
const EDIT_WORDS = new Set(["edit", "write", "patch", "delete", "move", "rename"]);
const SEARCH_WORDS = new Set(["search", "grep", "glob", "find", "query"]);
const READ_WORDS = new Set(["read", "cat", "open", "list", "stat"]);
const CAPTURE_WORDS = new Set(["capture", "screenshot", "image", "record"]);

const BIT_COMMAND = 1;
const BIT_EDIT = 2;
const BIT_SEARCH = 4;
const BIT_READ = 8;
const BIT_CAPTURE = 16;

function hasNonWhitespace(text: string): boolean {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c > 32 && c < 127) return true;
    if (c >= 128) return text.trim().length > 0;
  }
  return false;
}

function classifyWord(word: string): number {
  if (COMMAND_WORDS.has(word)) return BIT_COMMAND;
  if (EDIT_WORDS.has(word)) return BIT_EDIT;
  if (SEARCH_WORDS.has(word)) return BIT_SEARCH;
  if (READ_WORDS.has(word)) return BIT_READ;
  if (CAPTURE_WORDS.has(word)) return BIT_CAPTURE;
  return 0;
}

function scanKindTokens(source: string, bits: number): number {
  const len = source.length;
  let i = 0;
  while (i < len) {
    const c = source.charCodeAt(i);
    if (c >= 128) return -1;
    const isAlnum = (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57);
    if (!isAlnum) {
      i += 1;
      continue;
    }
    const start = i;
    let hasUpper = c >= 65 && c <= 90;
    let prevLower = c >= 97 && c <= 122;
    i += 1;
    while (i < len) {
      const ch = source.charCodeAt(i);
      if (ch >= 128) return -1;
      const lower = ch >= 97 && ch <= 122;
      const upper = ch >= 65 && ch <= 90;
      const digit = ch >= 48 && ch <= 57;
      if (!lower && !upper && !digit) break;
      if (prevLower && upper) break;
      if (upper) hasUpper = true;
      prevLower = lower;
      i += 1;
    }
    const raw = start === 0 && i === len ? source : source.slice(start, i);
    const word = hasUpper ? raw.toLowerCase() : raw;
    bits |= classifyWord(word);
    if ((bits & BIT_COMMAND) !== 0) return bits;
  }
  return bits;
}

function titleizeToolName(name: string): string {
  const len = name.length;
  let out = "";
  let prevAlnum = false;
  let i = 0;
  while (i < len) {
    const c = name.charCodeAt(i);
    if (c === 95 || c === 45) {
      out += " ";
      prevAlnum = false;
      i += 1;
      while (i < len && (name.charCodeAt(i) === 95 || name.charCodeAt(i) === 45)) i += 1;
      continue;
    }
    const isLower = c >= 97 && c <= 122;
    const isAlnum = isLower || (c >= 65 && c <= 90) || (c >= 48 && c <= 57);
    if (isAlnum) {
      out += !prevAlnum && isLower ? String.fromCharCode(c - 32) : name[i]!;
      prevAlnum = true;
    } else {
      out += name[i]!;
      prevAlnum = false;
    }
    i += 1;
  }
  return out;
}

/** True when a step carries no user-helpful result and is only protocol/UI noise. */
export function isHomeToolNoise(step: HomeRunStep): boolean {
  if (step.kind !== "tool" || !step.tool) return true;
  const tool = step.tool;
  if (tool.files.length > 0) return false;
  if ((!tool.output || !hasNonWhitespace(tool.output)) && LOADED_TOOL_NAMES.test(tool.name)) return true;
  if (tool.input) return false;
  const title = tool.title ?? "";
  const output = tool.output ?? "";
  if (!title && !output) return true;
  const text = title && output ? `${title} ${output}`.trim() : (title || output).trim();
  return !text || WAITING_TEXT.test(text);
}

function inputString(step: HomeRunStep, key: string): string | undefined {
  const input = step.tool?.input;
  if (!input || typeof input !== "object") return undefined;
  const value = (input as Record<string, unknown>)[key];
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

/** A one-line title suitable for the collapsed step list; raw JSON keys never reach this output. */
export function homeToolTitle(step: HomeRunStep): string {
  const tool = step.tool;
  if (!tool) return "Tool call";
  const command = inputString(step, "command") ?? inputString(step, "cmd");
  if (command) {
    const nl = command.indexOf("\n");
    return (nl < 0 ? command : command.slice(0, nl)).trim().slice(0, 120);
  }
  const explicit = tool.title?.trim();
  if (
    explicit &&
    !(
      explicit.charCodeAt(0) === 123 &&
      explicit.charCodeAt(explicit.length - 1) === 125 &&
      JSON_OBJECT_RE.test(explicit)
    )
  ) {
    return explicit;
  }
  const subject = inputString(step, "file_path") ?? inputString(step, "path") ?? inputString(step, "query");
  if (subject) return `${tool.name} ${subject}`.trim().slice(0, 120);
  return titleizeToolName(tool.name);
}

export function homeToolKind(step: HomeRunStep): HomeToolKind {
  const tool = step.tool;
  const name = tool?.name ?? "";
  if (name.length === 9 && name.toLowerCase() === "todowrite") return "tool";
  const kindStr = tool?.kind ?? "";
  let bits = 0;
  if (kindStr) bits = scanKindTokens(kindStr, bits);
  if (bits >= 0 && (bits & BIT_COMMAND) === 0 && name) {
    bits = scanKindTokens(name, bits);
  }
  if (bits < 0) {
    bits = 0;
    const value = `${kindStr} ${name}`;
    const tokens = value.replace(CAMEL_BOUNDARY_RE, "$1 $2").toLowerCase().split(NON_ALNUM_RE);
    for (let i = 0; i < tokens.length; i += 1) {
      bits |= classifyWord(tokens[i]!);
      if ((bits & BIT_COMMAND) !== 0) return "command";
    }
  }
  if ((bits & BIT_COMMAND) !== 0) return "command";
  if ((bits & BIT_EDIT) !== 0) return "edit";
  const files = tool?.files;
  if (files) {
    for (let i = 0; i < files.length; i += 1) {
      if (files[i]!.newText !== undefined) return "edit";
    }
  }
  if ((bits & BIT_SEARCH) !== 0) return "search";
  if ((bits & BIT_READ) !== 0) return "read";
  if (step.attachments.length > 0 || (bits & BIT_CAPTURE) !== 0) return "capture";
  return "tool";
}

/** Build the concise Home summary while retaining source steps for drill-in details. */
export function homeToolGroup(steps: readonly HomeRunStep[]): HomeToolGroup {
  const entries: HomeToolEntry[] = [];
  let cCommand = 0;
  let cRead = 0;
  let cEdit = 0;
  let cSearch = 0;
  let cCapture = 0;
  let cTool = 0;
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    if (isHomeToolNoise(step)) continue;
    const kind = homeToolKind(step);
    entries.push({ step, kind, title: homeToolTitle(step) });
    if (kind === "command") cCommand += 1;
    else if (kind === "read") cRead += 1;
    else if (kind === "edit") cEdit += 1;
    else if (kind === "search") cSearch += 1;
    else if (kind === "capture") cCapture += 1;
    else cTool += 1;
  }
  if (entries.length === 0) return { entries, summary: "No visible tool calls" };
  let summary = "";
  if (cCommand > 0) summary += `${cCommand} ${cCommand === 1 ? "command" : "commands"}`;
  if (cRead > 0) summary += `${summary ? ", " : ""}${cRead} ${cRead === 1 ? "read" : "reads"}`;
  if (cEdit > 0) summary += `${summary ? ", " : ""}${cEdit} ${cEdit === 1 ? "edit" : "edits"}`;
  if (cSearch > 0) summary += `${summary ? ", " : ""}${cSearch} ${cSearch === 1 ? "search" : "searchs"}`;
  if (cCapture > 0) summary += `${summary ? ", " : ""}${cCapture} ${cCapture === 1 ? "capture" : "captures"}`;
  if (cTool > 0) summary += `${summary ? ", " : ""}${cTool} ${cTool === 1 ? "tool" : "tools"}`;
  return { entries, summary: `Ran ${summary}` };
}

export function runBlocks(run: HomeRun, steps: readonly HomeRunStep[]): RunBlock[] {
  const blocks: RunBlock[] = [];
  let items: AcpmuxActivity[] = [];
  let first: HomeRunStep | undefined;
  const flush = () => {
    if (!first || items.length === 0) return;
    blocks.push({
      kind: "tools",
      key: `tools-${first.id}`,
      row: {
        id: `${run.id}:${first.id}`,
        version: run.rev,
        at: first.at,
        kind: "activity",
        items,
        // Every call on its own row: a run is read step by step, never folded into one line.
        settled: false,
      },
    });
    items = [];
    first = undefined;
  };
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    if (step.kind === "tool") {
      first ??= step;
      items.push(stepActivity(step));
    } else {
      flush();
      blocks.push({ kind: step.kind, key: step.id, step });
    }
  }
  flush();
  return blocks;
}
