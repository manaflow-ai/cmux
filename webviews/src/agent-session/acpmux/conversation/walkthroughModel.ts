// A browser walkthrough an agent ran before it said a UI change was done: the REPL's
// `verifyFlow(port, steps)` (cmux-browser-host js/api.js) clicks through the flow, takes one
// screenshot per step and ends its printed result with one `cmux.walkthrough {json}` line. This
// reads that line back out of the call's output, wherever the call ran (`browser_repl_eval`, a
// `cmux_exec` script, `cmux-browser-host eval` in a shell), so the turn draws the walkthrough as a
// strip under its answer (Walkthrough.tsx) with a pass or fail mark per step.
import type { AcpmuxActivity, AcpmuxRow } from "../model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type WalkthroughStep = {
  n: number;
  line: string;
  ok: boolean;
  skipped: boolean;
  error?: string;
  /// The step's screenshot file, when the page could be drawn.
  image?: string;
};

export type Walkthrough = {
  url: string;
  passed: boolean;
  /// Why the flow could not start (no dev server), when it could not.
  error?: string;
  steps: WalkthroughStep[];
};

const MARK = "cmux.walkthrough ";
/// verifyFlow runs at most 12 steps, plus the open it adds.
const MAX_STEPS = 13;
const MAX_LINE = 140;
const MAX_ERROR = 240;
/// `[Image 1280x720 jpeg: /path/run-1.jpg]`, as the REPL prints an image.
const IMAGE = /^\[Image \d+x\d+ \w+: (\/[^\]]+)\]$/;

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
const text = (value: unknown, max: number): string | undefined =>
  typeof value === "string" && value.trim() ? value.trim().slice(0, max) : undefined;

function step(value: unknown, index: number): WalkthroughStep | undefined {
  const raw = record(value);
  const line = raw && text(raw.line, MAX_LINE);
  if (!raw || !line) return undefined;
  const shot = typeof raw.screenshot === "string" ? IMAGE.exec(raw.screenshot)?.[1] : undefined;
  const error = text(raw.error, MAX_ERROR);
  const out: WalkthroughStep = {
    n: typeof raw.n === "number" ? raw.n : index + 1,
    line,
    ok: raw.ok === true,
    skipped: raw.skipped === true,
  };
  if (error) out.error = error;
  if (shot) out.image = shot;
  return out;
}

/// The walkthrough a `cmux.walkthrough` line holds, or undefined when it holds none.
export function parseWalkthrough(json: string): Walkthrough | undefined {
  let value: unknown;
  try {
    value = JSON.parse(json);
  } catch {
    return undefined;
  }
  const raw = record(value);
  if (!raw || raw.walkthrough !== 1 || !Array.isArray(raw.steps)) return undefined;
  const rawSteps = raw.steps;
  const limit = rawSteps.length < MAX_STEPS ? rawSteps.length : MAX_STEPS;
  const steps: WalkthroughStep[] = [];
  let allOk = true;
  for (let i = 0; i < limit; i += 1) {
    const parsed = step(rawSteps[i], i);
    if (!parsed) continue;
    if (!parsed.ok) allOk = false;
    steps.push(parsed);
  }
  if (steps.length === 0) return undefined;
  const error = text(raw.error, MAX_ERROR);
  const result: Walkthrough = {
    url: text(raw.url, 2048) ?? "",
    // Passed only when every step it shows did: a forged `passed` never draws green over a red step.
    passed: raw.passed === true && allOk,
    steps,
  };
  if (error) result.error = error;
  return result;
}

/// The last walkthrough line in some text: a line that starts with the mark. The report's own notes
/// and selectors may hold the mark too, so a mark inside a line is never where the JSON starts.
function fromText(output: string): Walkthrough | undefined {
  for (let at = output.lastIndexOf(MARK); at >= 0; at = at ? output.lastIndexOf(MARK, at - 1) : -1) {
    if (at > 0 && output[at - 1] !== "\n") continue;
    const end = output.indexOf("\n", at);
    return parseWalkthrough(output.slice(at + MARK.length, end < 0 ? undefined : end));
  }
  return undefined;
}

/// How deep the envelope walk goes, counting each JSON string it decodes as a level: an MCP
/// result's `content[].text`, a `cmux_exec` answer's `logs[]` holding the REPL's result as JSON,
/// sit well inside it. Deeper output (any tool can print 5,000 nested arrays) is not looked at.
const MAX_DEPTH = 12;
/// The most values the walk visits, so a wide envelope costs no more than a deep one.
const MAX_VISITS = 4096;

/// The last walkthrough inside a JSON envelope: its strings, and the JSON a string holds (a
/// serialized REPL result in a script's logs), walked without recursion and within both bounds.
function fromEnvelope(root: unknown): Walkthrough | undefined {
  const stack: { value: unknown; depth: number }[] = [{ value: root, depth: 0 }];
  for (let visits = 0; stack.length && visits < MAX_VISITS; visits += 1) {
    const { value, depth } = stack.pop()!;
    if (depth > MAX_DEPTH) continue;
    if (typeof value === "string") {
      if (!value.includes(MARK)) continue;
      const read = fromText(value) ?? decoded(value, depth);
      // Strings are popped last first: the first one read is the output's last walkthrough.
      if (read) return read;
      continue;
    }
    if (Array.isArray(value)) {
      for (let i = 0; i < value.length; i += 1) stack.push({ value: value[i], depth: depth + 1 });
    } else if (value && typeof value === "object") {
      const obj = value as Record<string, unknown>;
      for (const key in obj) {
        if (Object.prototype.hasOwnProperty.call(obj, key)) stack.push({ value: obj[key], depth: depth + 1 });
      }
    }
  }
  return undefined;

  function decoded(text: string, depth: number): Walkthrough | undefined {
    const trimmed = text.trim();
    const first = trimmed.charCodeAt(0);
    if (first !== 91 && first !== 123 && first !== 34) return undefined;
    try {
      stack.push({ value: JSON.parse(trimmed), depth: depth + 1 });
    } catch {
      // Not JSON: a string that only mentions the mark.
    }
    return undefined;
  }
}

const toolWalkthroughCache = new WeakMap<
  Tool,
  { output: string; status: Tool["status"]; result: Walkthrough | undefined }
>();

/// The walkthrough a finished call printed, read from its output as it came or from inside the
/// JSON envelope a harness wrapped it in. Cheap for every other call: it looks for the mark first.
/// Never throws: a call's output is any text a tool printed, and turn shaping must not fail on it.
export function toolWalkthrough(tool: Tool | undefined): Walkthrough | undefined {
  const output = tool?.output;
  if (!tool || !output || tool.status !== "completed" || !output.includes("cmux.walkthrough")) return undefined;
  const cached = toolWalkthroughCache.get(tool);
  if (cached && cached.output === output && cached.status === tool.status) return cached.result;
  let result: Walkthrough | undefined;
  try {
    const direct = fromText(output);
    if (direct) result = direct;
    else {
      const trimmed = output.trim();
      const first = trimmed.charCodeAt(0);
      result = first === 91 || first === 123 ? fromEnvelope(JSON.parse(trimmed)) : undefined;
    }
  } catch {
    result = undefined;
  }
  toolWalkthroughCache.set(tool, { output, status: tool.status, result });
  return result;
}

/// The last walkthrough among a turn's rows: the one the turn ends on, after any fix it made.
export function lastWalkthrough(rows: readonly AcpmuxRow[]): Walkthrough | undefined {
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (row.kind !== "activity") continue;
    const items = row.items;
    if (!items) continue;
    for (let index = items.length - 1; index >= 0; index -= 1) {
      const found = toolWalkthrough(items[index]!.tool);
      if (found) return found;
    }
  }
  return undefined;
}
