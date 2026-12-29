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
const SEPARATOR_RUN_RE = /[_-]+/g;
const WORD_START_RE = /\b\w/g;
const TODO_WRITE_RE = /^todowrite$/i;
const CAMEL_BOUNDARY_RE = /([a-z])([A-Z])/g;
const NON_ALNUM_RE = /[^a-z0-9]+/;
const COMMAND_WORDS = new Set(["shell", "bash", "zsh", "fish", "sh", "command", "terminal", "exec", "execute", "run"]);
const EDIT_WORDS = new Set(["edit", "write", "patch", "delete", "move", "rename"]);
const SEARCH_WORDS = new Set(["search", "grep", "glob", "find", "query"]);
const READ_WORDS = new Set(["read", "cat", "open", "list", "stat"]);
const CAPTURE_WORDS = new Set(["capture", "screenshot", "image", "record"]);
const HOME_TOOL_KINDS: readonly HomeToolKind[] = ["command", "read", "edit", "search", "capture", "tool"];
const HOME_TOOL_LABELS: Record<HomeToolKind, string> = {
  command: "command",
  read: "read",
  edit: "edit",
  search: "search",
  capture: "capture",
  tool: "tool",
};

function hasAnyWord(tokens: readonly string[], words: ReadonlySet<string>): boolean {
  for (let i = 0; i < tokens.length; i += 1) {
    if (words.has(tokens[i]!)) return true;
  }
  return false;
}

/** True when a step carries no user-helpful result and is only protocol/UI noise. */
export function isHomeToolNoise(step: HomeRunStep): boolean {
  if (step.kind !== "tool" || !step.tool) return true;
  const tool = step.tool;
  if (LOADED_TOOL_NAMES.test(tool.name) && !tool.files.length && !tool.output?.trim()) return true;
  const text = `${tool.title ?? ""} ${tool.output ?? ""}`.trim();
  return !tool.input && !tool.files.length && (!text || WAITING_TEXT.test(text));
}

function inputString(step: HomeRunStep, key: string): string | undefined {
  const input = step.tool?.input;
  if (!input || typeof input !== "object") return undefined;
  const value = (input as Record<string, unknown>)[key];
  return typeof value === "string" && value.trim() ? value.trim() : undefined;
}

/** A one-line title suitable for the collapsed step list; raw JSON keys never reach this output. */
export function homeToolTitle(step: HomeRunStep): string {
  const tool = step.tool;
  if (!tool) return "Tool call";
  const explicit = tool.title?.trim();
  const command = inputString(step, "command") ?? inputString(step, "cmd");
  if (command) {
    const nl = command.indexOf("\n");
    return (nl < 0 ? command : command.slice(0, nl)).trim().slice(0, 120);
  }
  if (explicit && !JSON_OBJECT_RE.test(explicit)) return explicit;
  const subject = inputString(step, "file_path") ?? inputString(step, "path") ?? inputString(step, "query");
  if (subject) return `${tool.name} ${subject}`.trim().slice(0, 120);
  return tool.name.replace(SEPARATOR_RUN_RE, " ").replace(WORD_START_RE, (letter) => letter.toUpperCase());
}

export function homeToolKind(step: HomeRunStep): HomeToolKind {
  const name = step.tool?.name ?? "";
  if (TODO_WRITE_RE.test(name)) return "tool";
  const value = `${step.tool?.kind ?? ""} ${name}`;
  const tokens = value.replace(CAMEL_BOUNDARY_RE, "$1 $2").toLowerCase().split(NON_ALNUM_RE);
  if (hasAnyWord(tokens, COMMAND_WORDS)) return "command";
  if (hasAnyWord(tokens, EDIT_WORDS) || step.tool?.files.some((file) => file.newText !== undefined)) return "edit";
  if (hasAnyWord(tokens, SEARCH_WORDS)) return "search";
  if (hasAnyWord(tokens, READ_WORDS)) return "read";
  if (step.attachments.length > 0 || hasAnyWord(tokens, CAPTURE_WORDS)) return "capture";
  return "tool";
}

/** Build the concise Home summary while retaining source steps for drill-in details. */
export function homeToolGroup(steps: readonly HomeRunStep[]): HomeToolGroup {
  const entries: HomeToolEntry[] = [];
  const counts: Record<HomeToolKind, number> = { command: 0, read: 0, edit: 0, search: 0, capture: 0, tool: 0 };
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    if (isHomeToolNoise(step)) continue;
    const kind = homeToolKind(step);
    counts[kind] += 1;
    entries.push({ step, kind, title: homeToolTitle(step) });
  }
  if (entries.length === 0) return { entries, summary: "No visible tool calls" };
  const parts: string[] = [];
  for (let i = 0; i < HOME_TOOL_KINDS.length; i += 1) {
    const kind = HOME_TOOL_KINDS[i]!;
    const count = counts[kind];
    if (count > 0) parts.push(`${count} ${HOME_TOOL_LABELS[kind]}${count === 1 ? "" : "s"}`);
  }
  return { entries, summary: `Ran ${parts.join(", ")}` };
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
  for (const step of steps) {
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
