// Computer Use tool-call recognition and human-readable transcript titles ("Using Computer Use:
// click Chrome", "Used Computer Use: get UI tree Chrome") for both direct MCP calls
// (`cmux-computer-use`, `cu_*`, `cua_*`) and `cmux_exec` scripts invoking `cu.*` / `cu_*`.
import type { Translate } from "../i18n";
import type { AcpmuxActivity } from "../model";
import { execView, isCmuxExec } from "./cmuxExec";
import type { McpCall, McpNames } from "./mcpCalls";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const COMPUTER_USE_SERVER = /^cmux[-_]computer[-_]use$/i;
const COMPUTER_USE_TOOL = /^cua?_/i;
const ACTION_SEP_RE = /[_.\-\s]+/;
const TRAILING_COLON_RE = /:\s*$/;

/// Acting tools outrank passive inspection calls (screenshots, UI trees, window lists) when
/// picking the headline step of a multi-step Computer Use script.
const ACTING_ACTIONS = new Set([
  "click",
  "move_pointer",
  "type_text",
  "press_key",
  "scroll",
  "drag",
  "set_value",
  "perform_action",
  "launch_app",
  "dismiss_alert",
  "batch",
]);

/// Selectors or opaque numeric/workspace/UUID ids that should not appear as an app or window name.
const OPAQUE_TARGET = /^(?:current|focused|ws_[\w-]+|\d+|[0-9a-f]{8}-[0-9a-f-]{27,}|[0-9A-HJKMNP-TV-Z]{26})$/i;
const TARGET_KEYS = ["window_id", "app", "app_name", "name", "title"] as const;

/// Whether a single MCP call (direct or via `cmux_exec`) invokes Computer Use.
export function isComputerUseCall(call: McpCall, tool: Tool): boolean {
  if (COMPUTER_USE_SERVER.test(call.server) || COMPUTER_USE_TOOL.test(call.tool)) return true;
  if (!isCmuxExec(call)) return false;
  const view = execView(tool, call.args);
  for (let i = 0; i < view.scriptCalls.length; i += 1) {
    if (COMPUTER_USE_TOOL.test(view.scriptCalls[i]!)) return true;
  }
  const log = view.answer?.callLog;
  if (log) {
    for (let i = 0; i < log.length; i += 1) {
      if (COMPUTER_USE_TOOL.test(log[i]!.name)) return true;
    }
  }
  return false;
}

/// Strips the `cu_` / `cua_` prefix and formats the action name in plain words (`cu_get_ui_tree` -> `get UI tree`).
function normalizeAction(raw: string): string {
  return raw.replace(COMPUTER_USE_TOOL, "").trim().toLowerCase();
}

function spokenAction(normalized: string): string {
  const parts = normalized.split(ACTION_SEP_RE);
  const words: string[] = [];
  for (const word of parts) {
    if (!word) continue;
    words.push(word === "ui" ? "UI" : word);
  }
  return words.join(" ") || normalized;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

const SCRIPT_TARGET_RE = /\b(?:window_id|app|app_name)\s*:\s*(["'`])([^"'`\n\\]{1,80})\1/g;

function cleanTarget(value: unknown, names: McpNames): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  if (!trimmed || trimmed.length > 80 || trimmed.includes("${") || trimmed.includes("\n") || trimmed.includes("\r"))
    return undefined;
  const resolved = names.get(trimmed) ?? trimmed;
  return OPAQUE_TARGET.test(resolved) ? undefined : resolved;
}

function argTarget(args: unknown, names: McpNames): string | undefined {
  if (!isRecord(args)) return undefined;
  for (let i = 0; i < TARGET_KEYS.length; i += 1) {
    const target = cleanTarget(args[TARGET_KEYS[i]!], names);
    if (target) return target;
  }
  return undefined;
}

function scriptTarget(source: string | undefined, names: McpNames): string | undefined {
  if (!source || (!source.includes("window_id") && !source.includes("app"))) return undefined;
  let only: string | undefined;
  SCRIPT_TARGET_RE.lastIndex = 0;
  for (let match = SCRIPT_TARGET_RE.exec(source); match !== null; match = SCRIPT_TARGET_RE.exec(source)) {
    const target = cleanTarget(match[2], names);
    if (!target) continue;
    if (only === undefined) only = target;
    else if (only !== target) return undefined;
  }
  return only;
}

type Step = { action: string; count: number };

function pickMainStep(steps: readonly Step[]): { main: Step; others: number } | undefined {
  if (!steps.length) return undefined;
  let bestActing: Step | undefined;
  let bestAny = steps[0]!;
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    if (step.count > bestAny.count) bestAny = step;
    if (ACTING_ACTIONS.has(step.action)) {
      if (!bestActing || step.count > bestActing.count) bestActing = step;
    }
  }
  return { main: bestActing ?? bestAny, others: steps.length - 1 };
}

function formatLine(
  t: Translate,
  running: boolean,
  action: string | undefined,
  target: string | undefined,
  count: number,
  others: number,
): string {
  const server = t("mention.computerUse");
  if (!action) {
    return running
      ? t("tools.mcp.using", { server, tool: "" }).replace(TRAILING_COLON_RE, "")
      : t("tools.mcp.usedServer", { server });
  }
  const spoken = spokenAction(action);
  const subject = target ? `${spoken} ${target}` : spoken;
  const counted = !running && count > 1 ? `${subject} ×${count}` : subject;
  const base = t(running ? "tools.mcp.using" : "tools.mcp.used", { server, tool: counted });
  return others > 0 ? t("tools.cmux.andMore", { action: base, n: others }) : base;
}

/// Human-readable title for one or more Computer Use tool calls, or undefined for non-Computer-Use calls.
export function computerUseTitle(
  t: Translate,
  calls: readonly McpCall[],
  tools: readonly Tool[],
  names: McpNames = new Map(),
  running = false,
): string | undefined {
  const first = calls[0];
  const tool = tools[0];
  if (!first || !tool) return undefined;
  if (!calls.every((call, index) => tools[index] && isComputerUseCall(call, tools[index]!))) return undefined;

  if (calls.length === 1 && isCmuxExec(first)) {
    const view = execView(tool, first.args);
    const target = scriptTarget(view.script, names);
    const answer = !running ? view.answer : undefined;
    if (answer) {
      const complete = !answer.truncated && answer.callLog.length >= answer.calls;
      const counts = new Map<string, { action: string; count: number; ok: number }>();
      for (const entry of answer.callLog) {
        if (!COMPUTER_USE_TOOL.test(entry.name)) continue;
        const action = normalizeAction(entry.name);
        let step = counts.get(action);
        if (!step) {
          step = { action, count: 0, ok: 0 };
          counts.set(action, step);
        }
        step.count += 1;
        if (entry.ok) step.ok += 1;
      }
      if (counts.size > 0) {
        const steps: Step[] = [];
        for (const { action, count, ok } of counts.values()) steps.push({ action, count: ok || count });
        const picked = pickMainStep(steps);
        if (picked) {
          return formatLine(
            t,
            false,
            picked.main.action,
            target,
            complete ? picked.main.count : 1,
            complete ? picked.others : Math.max(answer.calls - 1, picked.others),
          );
        }
      }
      const scriptSteps: Step[] = [];
      for (const name of view.scriptCalls) {
        if (COMPUTER_USE_TOOL.test(name)) scriptSteps.push({ action: normalizeAction(name), count: 1 });
      }
      const picked = pickMainStep(scriptSteps);
      if (picked) {
        return formatLine(t, false, picked.main.action, target, 1, Math.max(answer.calls - 1, picked.others));
      }
    }
    const scriptSteps: Step[] = [];
    for (const name of view.scriptCalls) {
      if (COMPUTER_USE_TOOL.test(name)) scriptSteps.push({ action: normalizeAction(name), count: 1 });
    }
    const picked = pickMainStep(scriptSteps);
    return formatLine(t, running, picked?.main.action, target, 1, picked?.others ?? 0);
  }

  let sharedTarget = argTarget(first.args, names);
  for (let i = 1; i < calls.length; i += 1) {
    if (argTarget(calls[i]!.args, names) !== sharedTarget) {
      sharedTarget = undefined;
      break;
    }
  }
  return formatLine(t, running, normalizeAction(first.tool), sharedTarget, calls.length, 0);
}
