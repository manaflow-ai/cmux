// The acpmux MCP server's `wrap_up` tool (acpmux_mcp.rs): the agent's own end-of-turn box, typed.
// The agent calls it as the last step of a turn with `{recap, ask?, actions?}`. It arrives in the
// transcript as an ordinary tool call; this reads it back out, so the turn draws it as the
// next-step card (NextStepCard.tsx) under its answer, and drops the call's own row. Leo,
// 2026-11-03, watching Claude Code Desktop's next-step box: "yo i want this kind of feature in
// cmux-next too". Reference: claude/web/october-recap-card (cmux-design-references).
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { isCmuxExec, readAnswer } from "./cmuxExec";
import { mcpCall } from "./mcpCalls";
import { readRun } from "./customizeRun";
import type { NextStepAsk, NextStepOption } from "./nextStepAsk";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// The tool's name on acpmux's own server; behind the folding `cmux` server it is `acpmux_wrap_up`,
/// which a code-mode chat calls from a `cmux_exec` script.
export const WRAP_UP = "wrap_up";
const FOLDED = "acpmux_wrap_up";
/// The most answers a card draws; the tool asks for one or two.
const MAX_ACTIONS = 4;
const MAX_LABEL = 80;

const WRAP_UP_TITLE_RE = /^(?:(?:acpmux\.)?wrap_up|(?:cmux\.)?acpmux_wrap_up)$/;
const WRAP_UP_VERB = { try: "Try it on", keep: "Keep", revert: "Revert" } as const; // l10n-allow: a prompt to the agent

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;

function words(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
}

function startsWithBrace(text: string): boolean {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 123) return true;
    if (c === 32 || (c >= 9 && c <= 13)) continue;
    if (c < 128) return false;
    return text.trimStart().startsWith("{");
  }
  return false;
}

function parse(summary: string | undefined): unknown {
  if (!summary || !startsWithBrace(summary)) return undefined;
  try {
    return JSON.parse(summary);
  } catch {
    return undefined;
  }
}

/// Whether a tool call is the wrap-up call, under any of the names a harness gives it
/// (`mcp__acpmux__wrap_up`, `mcp__cmux__acpmux_wrap_up`, Codex's `{server, tool}` or a dotted name).
/// A `cmux_exec` script that called it is not: it may have done other work (`execWrapUp`).
export function isWrapUp(tool: Tool | undefined): tool is Tool {
  if (!tool || tool.command) return false;
  // Cheap first: every name it goes by, and Codex's `{server, tool}` input, holds the words.
  if (!tool.title.includes(WRAP_UP) && !tool.inputSummary?.includes(WRAP_UP)) return false;
  const call = mcpCall(tool);
  if (call)
    return (call.server === "acpmux" && call.tool === WRAP_UP) || (call.server === "cmux" && call.tool === FOLDED);
  return WRAP_UP_TITLE_RE.test(tool.title.trim());
}

/// A finished `cmux_exec` script that called the wrap-up (the default code-mode chat calls
/// `cmux.acpmux_wrap_up(...)` from one): what its last such call showed, and whether that call was
/// all the script did, so its row can go.
export function execWrapUp(tool: Tool | undefined): { shown: Record<string, unknown>; only: boolean } | undefined {
  if (!tool?.output || tool.command || !tool.inputSummary?.includes(FOLDED)) return undefined;
  const call = mcpCall(tool);
  if (!call || !isCmuxExec(call)) return undefined;
  const log = readAnswer(tool.output)?.callLog;
  if (!log || log.length === 0) return undefined;
  let shown: Record<string, unknown> | undefined;
  let only = true;
  for (let i = log.length - 1; i >= 0; i -= 1) {
    const entry = log[i]!;
    if (entry.name !== FOLDED) {
      only = false;
    } else if (!shown && entry.ok && entry.shown) {
      shown = entry.shown;
    }
  }
  return shown ? { shown, only } : undefined;
}

/// The call's card: its question with one to four answers. A question without answers gets Yes and
/// Not now, as a yes-or-no tagged ask does. The recap is not read: the agent writes it in its
/// answer. A recap alone is a card with no question, which draws nothing but still takes back an
/// earlier question and settles older cards (turns.ts `settleNextSteps`). Undefined when the call
/// carries no recap and no question, or failed.
export function wrapUpAsk(tool: Tool): NextStepAsk | undefined {
  if (tool.status === "failed") return undefined;
  const exec = execWrapUp(tool);
  if (exec) return askOf(exec.shown);
  const call = mcpCall(tool);
  const args = record(call ? call.args : parse(tool.inputSummary));
  return args ? askOf(args) : undefined;
}

// A bracket word at the very start of the question, as the rulebook tags an ask ("[trust] Trust
// ~/fun/cmux for the new sub-session?"): any word, not only the hat's known tags; not a
// reference such as "[#43627]" or "[PR 12]".
const LEADING_TAG = /^\[([a-z][a-z -]{0,22})\]:?\s*/i;

/// The question without its leading bracket word, and that word lowercased. Leo, 2026-11-19, on a
/// pinned ask that read "[trust] Trust ~/fun/cmux ...": "odd looking". A tag with nothing after it
/// stays the question.
export function splitLeadingTag(question: string): { question: string; label?: string } {
  const match = LEADING_TAG.exec(question);
  const label = match?.[1]!.trim().toLowerCase();
  const rest = match ? question.slice(match[0].length).trim() : "";
  if (!match || !label || !rest) return { question };
  return { question: rest.charAt(0).toUpperCase() + rest.slice(1), label };
}

/// The question as the card draws it: without the leading bracket word its label chips.
export function shownQuestion(ask: NextStepAsk): string {
  return ask.label ? splitLeadingTag(ask.question).question : ask.question;
}

/// The other names the tool takes for each field (`ALIASES` in acpmux_mcp_wrap_up.rs): a call
/// that sent `summary` for `recap` is accepted, so its card draws it too (cmuxterm-hq#18786).
const ALIASES: Record<string, readonly string[]> = {
  recap: ["summary", "message", "text", "result"],
  ask: ["question"],
  actions: ["options", "buttons", "answers"],
};
function field(args: Record<string, unknown>, name: string): unknown {
  const direct = args[name];
  if (direct != null) return direct;
  const aliases = ALIASES[name];
  if (!aliases) return undefined;
  for (let i = 0; i < aliases.length; i += 1) {
    const value = args[aliases[i]!];
    if (value != null) return value;
  }
  return undefined;
}

function askOf(args: Record<string, unknown>): NextStepAsk | undefined {
  // The question stays as asked: an answer quotes it (`answerPrompt`), and `answerOf` and `askKey`
  // match it whole. The card draws it without its tag (`shownQuestion`).
  const question = words(field(args, "ask"));
  if (!question) return words(field(args, "recap")) ? { tag: WRAP_UP, question: "", options: [], rest: "" } : undefined;
  const label = splitLeadingTag(question).label;
  // An action is its label, or `{label, run}` (customizeRun.ts): a typed action keeps its run.
  // A `run` the daemon would refuse is dropped, and the button stays an ordinary answer; a typed
  // action with no label is named for its verb.
  const actions = field(args, "actions");
  const picked: NextStepOption[] = [];
  if (Array.isArray(actions)) {
    for (let i = 0; i < actions.length; i += 1) {
      const action = actions[i];
      const object = typeof action === "string" ? undefined : record(action);
      const run = object ? readRun(object.run) : undefined;
      const optionLabel =
        words(typeof action === "string" ? action : object?.label) ?? (run && WRAP_UP_VERB[run.customize]);
      if (optionLabel === undefined || optionLabel.length > MAX_LABEL) continue;
      let dup = false;
      for (let j = 0; j < picked.length; j += 1) {
        if (picked[j]!.label === optionLabel) {
          dup = true;
          break;
        }
      }
      if (dup) continue;
      picked.push(run ? { label: optionLabel, run } : { label: optionLabel });
      if (picked.length >= MAX_ACTIONS) break;
    }
  }
  const options: NextStepOption[] = picked.length
    ? picked
    : [
        { label: "Yes", key: "recap.yes" }, // l10n-allow: a prompt to the agent, not UI
        { label: "Not now", key: "recap.notNow" }, // l10n-allow: a prompt to the agent, not UI
      ];
  const ask: NextStepAsk = {
    tag: WRAP_UP,
    question,
    options,
    rest: "",
  };
  if (label) ask.label = label;
  return ask;
}

/// The last wrap-up call among a turn's rows, read as its card.
export function lastWrapUp(rows: readonly AcpmuxRow[]): NextStepAsk | undefined {
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (row.kind !== "activity") continue;
    const items = row.items ?? [];
    for (let index = items.length - 1; index >= 0; index -= 1) {
      const tool = items[index]!.tool;
      if (tool && (isWrapUp(tool) || execWrapUp(tool))) {
        const ask = wrapUpAsk(tool);
        if (ask) return ask;
      }
    }
  }
  return undefined;
}

/// The turn's rows without the wrap-up calls, which the card stands in for (and a script that did
/// nothing else): an activity row loses those items, and goes when they were all it held.
function isDrawnWrapUp(tool: Tool | undefined): boolean {
  if (!tool || tool.status !== "completed") return false;
  return (isWrapUp(tool) && wrapUpAsk(tool) !== undefined) || execWrapUp(tool)?.only === true;
}

export function withoutWrapUp(rows: readonly AcpmuxRow[]): AcpmuxRow[] {
  // Only a call the card stands in for goes: a failed or unfinished one keeps its row.
  const out: AcpmuxRow[] = [];
  for (let r = 0; r < rows.length; r += 1) {
    const row = rows[r]!;
    const rawItems = row.kind === "activity" ? row.items : undefined;
    if (!rawItems || rawItems.length === 0) {
      out.push(row);
      continue;
    }
    let filtered: AcpmuxActivity[] | undefined;
    for (let i = 0; i < rawItems.length; i += 1) {
      const item = rawItems[i]!;
      if (isDrawnWrapUp(item.tool)) {
        if (!filtered) filtered = rawItems.slice(0, i);
      } else if (filtered) {
        filtered.push(item);
      }
    }
    if (!filtered) out.push(row);
    else if (filtered.length > 0) out.push({ ...row, items: filtered });
  }
  return out;
}
