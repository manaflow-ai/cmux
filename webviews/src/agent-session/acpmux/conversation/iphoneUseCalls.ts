// iPhone Use tool calls (the cmux server's `ip_*` tools, and `ip.*` inside a `cmux_exec` script) as the
// transcript says them: what the agent did on the phone, in the call's tense ("Tapping “Settings” on
// iPhone", "Typed “hello” on iPhone", "Took a screenshot of iPhone"), never `mcp__cmux__ip_tap`. A
// tap names the element it hit (the result's label, else the call's), else the point it touched. The
// row's screenshot and failure draw as any MCP call's do (toolImages.ts, toolFailure.ts).
import type { StringKey, Translate } from "../i18n";
import type { AcpmuxActivity } from "../model";
import { execView, isCmuxExec } from "./cmuxExec";
import { IPHONE_USE_ACTIONS } from "./iphoneUseNames";
import type { McpCall } from "./mcpCalls";
import { parseJSONValue } from "./toolResult";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// The cmux server under any name a harness gives it, or a server of its own for the family.
const IPHONE_USE_SERVER = /^cmux(?:[-_](?:next|app|dev|iphone[-_]use))?$/i;
const IPHONE_USE_TOOL = /^ip_/i;

/// Acting steps outrank looking ones (screenshots, trees, lists) as a script's headline.
const ACTING = new Set([
  "tap",
  "double_tap",
  "long_press",
  "swipe",
  "drag",
  "type_text",
  "press_key",
  "press_button",
  "open_url",
  "launch_app",
  "boot",
]);

/// Ids a tree gives its elements (`12`, `e12`, `0.3.2`, a UUID) say nothing to a reader.
const OPAQUE_ELEMENT = /^(?:[A-Za-z]{0,4}[-_:#]?\d+(?:[.:/-]\d+)*|[0-9a-f]{8}-[0-9a-f-]{27,})$/i;
const MAX_QUOTED = 40;
const MAX_TARGET = 60;

type Phrase = { running: StringKey; done: StringKey };
type Gesture = Phrase & { named: Phrase; at: Phrase };

const GESTURES: Record<string, Gesture> = {
  tap: {
    running: "tools.iphone.tap.running",
    done: "tools.iphone.tap.done",
    named: { running: "tools.iphone.tap.runningNamed", done: "tools.iphone.tap.doneNamed" },
    at: { running: "tools.iphone.tap.runningAt", done: "tools.iphone.tap.doneAt" },
  },
  double_tap: {
    running: "tools.iphone.doubleTap.running",
    done: "tools.iphone.doubleTap.done",
    named: { running: "tools.iphone.doubleTap.runningNamed", done: "tools.iphone.doubleTap.doneNamed" },
    at: { running: "tools.iphone.doubleTap.runningAt", done: "tools.iphone.doubleTap.doneAt" },
  },
  long_press: {
    running: "tools.iphone.longPress.running",
    done: "tools.iphone.longPress.done",
    named: { running: "tools.iphone.longPress.runningNamed", done: "tools.iphone.longPress.doneNamed" },
    at: { running: "tools.iphone.longPress.runningAt", done: "tools.iphone.longPress.doneAt" },
  },
};

const PLAIN: Record<string, Phrase> = {
  swipe: { running: "tools.iphone.swipe.running", done: "tools.iphone.swipe.done" },
  drag: { running: "tools.iphone.drag.running", done: "tools.iphone.drag.done" },
  type_text: { running: "tools.iphone.typeText.running", done: "tools.iphone.typeText.done" },
  press_key: { running: "tools.iphone.pressKey.running", done: "tools.iphone.pressKey.done" },
  press_button: { running: "tools.iphone.pressButton.running", done: "tools.iphone.pressButton.done" },
  screenshot: { running: "tools.iphone.screenshot.running", done: "tools.iphone.screenshot.done" },
  get_ui_tree: { running: "tools.iphone.uiTree.running", done: "tools.iphone.uiTree.done" },
  open_url: { running: "tools.iphone.openUrl.running", done: "tools.iphone.openUrl.done" },
  launch_app: { running: "tools.iphone.launchApp.running", done: "tools.iphone.launchApp.done" },
  boot: { running: "tools.iphone.boot.running", done: "tools.iphone.boot.done" },
  wait: { running: "tools.iphone.wait.running", done: "tools.iphone.wait.done" },
  list_phones: { running: "tools.iphone.listPhones.running", done: "tools.iphone.listPhones.done" },
  status: { running: "tools.iphone.status.running", done: "tools.iphone.status.done" },
  batch: { running: "tools.iphone.batch.running", done: "tools.iphone.batch.done" },
};
const GENERIC: Phrase = { running: "tools.iphone.generic.running", done: "tools.iphone.generic.done" };
const TYPED: Phrase = { running: "tools.iphone.typeText.runningNamed", done: "tools.iphone.typeText.doneNamed" };
const PRESSED: Phrase = { running: "tools.iphone.pressKey.runningNamed", done: "tools.iphone.pressKey.doneNamed" };
const OPENED: Phrase = { running: "tools.iphone.open.runningNamed", done: "tools.iphone.open.doneNamed" };

const KEYS: Record<string, StringKey> = {
  return: "tools.iphone.key.return",
  enter: "tools.iphone.key.return",
  delete: "tools.iphone.key.delete",
  backspace: "tools.iphone.key.delete",
  escape: "tools.iphone.key.escape",
  esc: "tools.iphone.key.escape",
  tab: "tools.iphone.key.tab",
  space: "tools.iphone.key.space",
  up: "tools.iphone.key.up",
  down: "tools.iphone.key.down",
  left: "tools.iphone.key.left",
  right: "tools.iphone.key.right",
  home: "tools.iphone.key.home",
  end: "tools.iphone.key.end",
};
const BUTTONS: Record<string, StringKey> = {
  home: "tools.iphone.key.home",
  lock: "tools.iphone.button.lock",
  side: "tools.iphone.button.lock",
  volume_up: "tools.iphone.button.volumeUp",
  volume_down: "tools.iphone.button.volumeDown",
  siri: "tools.iphone.button.siri",
  app_switch: "tools.iphone.button.appSwitch",
  app_switcher: "tools.iphone.button.appSwitch",
};
/// Modifiers as the keyboard prints them, so they read the same in every language.
const MODIFIERS: Record<string, string> = {
  control: "⌃",
  ctrl: "⌃",
  option: "⌥",
  alt: "⌥",
  shift: "⇧",
  command: "⌘",
  cmd: "⌘",
};
const MODIFIER_ORDER = ["⌃", "⌥", "⇧", "⌘"];

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

/// `ip_tap` -> `tap`.
function actionOf(name: string): string {
  return name.replace(IPHONE_USE_TOOL, "").trim().toLowerCase();
}

/// Whether a single MCP call (direct or via `cmux_exec`) is iPhone Use.
export function isIPhoneUseCall(call: McpCall, tool: Tool): boolean {
  if (IPHONE_USE_TOOL.test(call.tool)) return IPHONE_USE_SERVER.test(call.server);
  if (!isCmuxExec(call)) return false;
  const view = execView(tool, call.args);
  if (view.scriptCalls.some((name) => IPHONE_USE_TOOL.test(name))) return true;
  return view.answer?.callLog.some((entry) => IPHONE_USE_TOOL.test(entry.name)) ?? false;
}

/// One line of text, cut to `max` characters; nothing for an empty or templated value.
function shortText(value: unknown, max: number): string | undefined {
  if (typeof value !== "string" || value.includes("${")) return undefined;
  const line = value.replace(/\s+/g, " ").trim();
  if (!line) return undefined;
  return line.length > max ? `${line.slice(0, max - 1).trimEnd()}…` : line;
}

/// The label of the element a result says the call hit (`{element: {label}}`, `{hit: {label}}`,
/// `element_label`), looked for in the response and in an MCP envelope's text blocks.
function resultLabel(output: string | undefined): string | undefined {
  if (!output) return undefined;
  const look = (value: unknown, depth: number): string | undefined => {
    if (depth > 4) return undefined;
    if (Array.isArray(value)) {
      for (const item of value) {
        const found = look(item, depth + 1);
        if (found) return found;
      }
      return undefined;
    }
    if (!isRecord(value)) return undefined;
    const direct = shortText(value.element_label ?? value.elementLabel, MAX_QUOTED);
    if (direct) return direct;
    for (const key of ["element", "hit", "target"]) {
      const inner = value[key];
      if (isRecord(inner)) {
        const label = shortText(inner.label ?? inner.title ?? inner.name, MAX_QUOTED);
        if (label) return label;
      }
    }
    if (value.type === "text" && typeof value.text === "string") return look(parseJSONValue(value.text), depth + 1);
    for (const key of ["content", "structuredContent", "result"]) {
      if (key in value) {
        const found = look(value[key], depth + 1);
        if (found) return found;
      }
    }
    return undefined;
  };
  return look(parseJSONValue(output), 0);
}

/// The element a call names, when its id reads as a label (`"Settings"`, not `"e12"`).
function argLabel(args: Record<string, unknown>): string | undefined {
  const label = shortText(args.label, MAX_QUOTED);
  if (label) return label;
  const element = shortText(args.element, MAX_QUOTED);
  return element && !OPAQUE_ELEMENT.test(element) ? element : undefined;
}

function coordinate(value: unknown): string | undefined {
  const number = typeof value === "string" && value.trim() ? Number(value) : value;
  return typeof number === "number" && Number.isFinite(number) ? String(Math.round(number)) : undefined;
}

function keyName(t: Translate, args: Record<string, unknown>): string | undefined {
  const raw = typeof args.key === "string" ? args.key.trim() : "";
  if (!raw) return undefined;
  const normalized = raw.toLowerCase().replace(/[\s-]+/g, "_");
  const named = KEYS[normalized] ?? KEYS[normalized.replace(/_?arrow$/, "")];
  const key = named ? t(named) : /^.$/u.test(raw) ? raw.toUpperCase() : undefined;
  if (!key) return undefined;
  const list = Array.isArray(args.modifiers)
    ? args.modifiers
    : typeof args.modifiers === "string"
      ? args.modifiers.split(/[\s,+]+/)
      : [];
  const symbols = new Set(
    list.flatMap((item) => (typeof item === "string" && MODIFIERS[item.trim().toLowerCase()]) || []),
  );
  const prefix = MODIFIER_ORDER.filter((symbol) => symbols.has(symbol)).join("");
  return `${prefix}${key}`;
}

function buttonName(t: Translate, args: Record<string, unknown>): string | undefined {
  const raw = typeof args.button === "string" ? args.button : typeof args.name === "string" ? args.name : "";
  const key =
    BUTTONS[
      raw
        .trim()
        .toLowerCase()
        .replace(/[\s-]+/g, "_")
    ];
  return key ? t(key) : undefined;
}

/// A link without its scheme's slashes when it is the web's (`example.com/a`), else as written.
function linkText(value: unknown): string | undefined {
  const text = shortText(value, MAX_TARGET * 2);
  if (!text) return undefined;
  return shortText(text.replace(/^https?:\/\//i, "").replace(/\/$/, ""), MAX_TARGET);
}

/// One step's line: its own words when it names what it acted on, else its action's.
function stepLine(
  t: Translate,
  action: string,
  args: Record<string, unknown>,
  output: string | undefined,
  running: boolean,
): string {
  const tense = (phrase: Phrase) => (running ? phrase.running : phrase.done);
  const gesture = GESTURES[action];
  if (gesture) {
    const target = (running ? undefined : resultLabel(output)) ?? argLabel(args);
    if (target) return t(tense(gesture.named), { target });
    const x = coordinate(args.x);
    const y = coordinate(args.y);
    if (x !== undefined && y !== undefined) return t(tense(gesture.at), { x, y });
    return t(tense(gesture));
  }
  if (action === "type_text") {
    const text = shortText(args.text, MAX_QUOTED);
    if (text) return t(tense(TYPED), { text });
  }
  if (action === "press_key") {
    const key = keyName(t, args);
    if (key) return t(tense(PRESSED), { key });
  }
  if (action === "press_button") {
    const key = buttonName(t, args);
    if (key) return t(tense(PRESSED), { key });
  }
  if (action === "open_url") {
    const target = linkText(args.url);
    if (target) return t(tense(OPENED), { target });
  }
  if (action === "launch_app") {
    const target = shortText(args.name ?? args.app ?? args.bundle_id ?? args.bundleId ?? args.bundle, MAX_TARGET);
    if (target) return t(tense(OPENED), { target });
  }
  return t(tense(PLAIN[action] ?? GENERIC));
}

type BatchStep = { action: string; args: Record<string, unknown> };

/// A batch's steps (`{steps: [{action|tool|name, …args}]}`), those naming a known iPhone Use action.
function batchSteps(args: Record<string, unknown>): BatchStep[] {
  const steps = Array.isArray(args.steps) ? args.steps : Array.isArray(args.actions) ? args.actions : [];
  return steps.flatMap((step) => {
    if (!isRecord(step)) return [];
    const name = step.action ?? step.tool ?? step.name ?? step.kind;
    if (typeof name !== "string") return [];
    const action = actionOf(name);
    if (!IPHONE_USE_ACTIONS.has(action) || action === "batch") return [];
    const inner = isRecord(step.args) ? step.args : isRecord(step.arguments) ? step.arguments : step;
    return [{ action, args: inner }];
  });
}

/// The headline of several steps: the first acting one, else the first.
function headline<T extends { action: string }>(steps: readonly T[]): T | undefined {
  return steps.find((step) => ACTING.has(step.action)) ?? steps[0];
}

function withOthers(t: Translate, line: string, others: number): string {
  return others > 0 ? t("tools.cmux.andMore", { action: line, n: others }) : line;
}

/// One direct `ip_*` call's line (a batch says its main step and how many others it took).
function callLine(t: Translate, call: McpCall, tool: Tool, running: boolean): string {
  const action = actionOf(call.tool);
  const args = isRecord(call.args) ? call.args : {};
  if (action === "batch") {
    const steps = batchSteps(args);
    const main = headline(steps);
    if (main) return withOthers(t, stepLine(t, main.action, main.args, undefined, running), steps.length - 1);
  }
  return stepLine(t, action, args, running ? undefined : tool.output, running);
}

/// Title for one or more iPhone Use calls, or undefined when any of them is not one.
export function iphoneUseTitle(
  t: Translate,
  calls: readonly McpCall[],
  tools: readonly Tool[],
  running = false,
): string | undefined {
  const first = calls[0];
  const tool = tools[0];
  if (!first || !tool) return undefined;
  if (!calls.every((call, index) => tools[index] && isIPhoneUseCall(call, tools[index]!))) return undefined;

  if (calls.length === 1 && isCmuxExec(first)) {
    const view = execView(tool, first.args);
    const answer = running ? undefined : view.answer;
    const logged = answer?.callLog.filter((entry) => IPHONE_USE_TOOL.test(entry.name)) ?? [];
    if (answer && logged.length) {
      const steps = logged.map((entry) => ({ action: actionOf(entry.name), ok: entry.ok }));
      const main = headline(steps.filter((step) => step.ok).length ? steps.filter((step) => step.ok) : steps)!;
      return withOthers(t, stepLine(t, main.action, {}, undefined, false), Math.max(answer.calls, logged.length) - 1);
    }
    const steps = view.scriptCalls
      .filter((name) => IPHONE_USE_TOOL.test(name))
      .map((name) => ({ action: actionOf(name) }));
    const main = headline(steps);
    const line = stepLine(t, main?.action ?? "", {}, undefined, running);
    const others = answer ? Math.max(answer.calls - 1, steps.length - 1) : steps.length - 1;
    return withOthers(t, line, Math.max(others, 0));
  }

  const line = callLine(t, first, tool, running);
  // The same call made again reads once, with its count ("Tapped “OK” on iPhone ×2").
  if (calls.length > 1) {
    const same = calls.every((call, index) => callLine(t, call, tools[index]!, running) === line);
    return same ? `${line} ×${calls.length}` : withOthers(t, line, calls.length - 1);
  }
  return line;
}
