// One step-words table (CMUX-2262): each action an MCP call does has three forms, the one said
// while it runs ("Reading Coordination hub"), once it is done ("Read Coordination hub") and when it
// failed ("Couldn't read Coordination hub"). Every place that says a step takes its words from here,
// so the row, its group and the running line never say one step two ways.
import type { StringKey } from "../i18n";
import type { McpAction } from "./mcpCalls";

/// Which of a step's three forms a line says.
export type StepForm = "running" | "done" | "failed";

/// The actions with a verb of their own. A message names whom it went to (its own keys) and a call
/// with no known verb says "Using/Used <server>"; neither is in the table.
export type StepAction = Exclude<McpAction, "message" | "call">;

/// The string key of each action's three forms.
export const STEP_WORDS: Readonly<Record<StepAction, Readonly<Record<StepForm, StringKey>>>> = Object.freeze({
  read: { running: "tools.mcp.read.running", done: "tools.mcp.read", failed: "tools.mcp.read.failed" },
  list: { running: "tools.mcp.list.running", done: "tools.mcp.list", failed: "tools.mcp.list.failed" },
  search: { running: "tools.mcp.search.running", done: "tools.mcp.search", failed: "tools.mcp.search.failed" },
  create: { running: "tools.mcp.create.running", done: "tools.mcp.create", failed: "tools.mcp.create.failed" },
  start: { running: "tools.mcp.start.running", done: "tools.mcp.start", failed: "tools.mcp.start.failed" },
  update: { running: "tools.mcp.update.running", done: "tools.mcp.update", failed: "tools.mcp.update.failed" },
  delete: { running: "tools.mcp.delete.running", done: "tools.mcp.delete", failed: "tools.mcp.delete.failed" },
});

/// The form a call's line takes: running while any call of the line runs, failed once every one
/// failed, else done (a line of calls of which only some failed says what was done and counts the
/// failures beside it).
export function stepForm(running: boolean, failed: boolean): StepForm {
  return running ? "running" : failed ? "failed" : "done";
}

/// The key of `action` in `form`.
export function stepKey(action: StepAction, form: StepForm): StringKey {
  return STEP_WORDS[action][form];
}
