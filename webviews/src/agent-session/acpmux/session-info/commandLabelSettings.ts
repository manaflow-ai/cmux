// The command rules a person configures (`agentPane.display.commandLabels` in cmux-next.json, which
// the host sends with the chat's other keys; Swift CommandLabelsSetting checks its shape). Each
// item is either a preset's name (commandRulePresets.ts) or a rule of their own:
//
//   "commandLabels": [
//     "cmux-fleet",
//     { "program": "deploy", "match": "^deploy (\\S+)", "label": "Deploying {1}",
//       "link": "https://deploys.example.com/{1}", "icon": "cloud" }
//   ]
//
// A rule of one's own:
// - `program`: the program it is about (a path's basename), or a list of them. Without one,
//   `match` is tried on every command.
// - `match`: a JavaScript regular expression, tried on the command cut to its program and that
//   program's arguments, joined by spaces (commandRules.ts `programWords`: no `cd X &&`, env
//   prefix, redirection or pipe). Without one, every command of `program` matches.
// - `label`: the line's words. `{0}` is the whole match, `{1}` and on its groups, `{name}` a named
//   group.
// - `link` (optional): a web address made the same way; only an http or https one is kept.
// - `icon` (optional): an icon name (icons/cmuxIcons.json), the terminal glyph by default.
// Items run in their order (for a command, the rules naming its program before those with only a
// pattern), before the built-in rules; one that is not a known preset or a valid
// rule is skipped, as is a pattern that does not compile.
import { chatDisplayValues, COMMAND_LABELS_KEY } from "../chatDisplay";
import { COMMAND_RULE_PRESETS } from "./commandRulePresets";
import type { CommandRule } from "./commandRules";

export { COMMAND_LABELS_KEY };

/// The longest command text a pattern of one's own is tried on, so a pattern that backtracks
/// cannot stall the tray on a huge line.
const MATCH_MAX = 2000;

const TEMPLATE_SLOT_RE = /\{(\w+)\}/g;
const DIGITS_RE = /^\d+$/;
const HTTP_URL_RE = /^https?:\/\/\S+$/i;
const MAX_COMPILED_PATTERNS = 64;
const compiledPatterns = new Map<string, RegExp | null>();

function compilePattern(source: string): RegExp | null {
  const cached = compiledPatterns.get(source);
  if (cached !== undefined) {
    compiledPatterns.delete(source);
    compiledPatterns.set(source, cached);
    return cached;
  }
  let re: RegExp | null = null;
  try {
    re = new RegExp(source);
  } catch {
    re = null;
  }
  if (compiledPatterns.size >= MAX_COMPILED_PATTERNS) {
    const oldest = compiledPatterns.keys().next().value;
    if (oldest !== undefined) compiledPatterns.delete(oldest);
  }
  compiledPatterns.set(source, re);
  return re;
}

const text = (value: unknown): string | undefined => (typeof value === "string" && value.trim() ? value : undefined);

/// `template` with `{0}`, `{1}` and `{name}` filled from `match` (or whole `line` when no pattern); missing groups are empty.
const fill = (template: string, match: RegExpExecArray | string) =>
  template.indexOf("{") < 0
    ? template
    : template.replace(TEMPLATE_SLOT_RE, (_, name: string) =>
        typeof match === "string"
          ? name === "0"
            ? match
            : ""
          : DIGITS_RE.test(name)
            ? (match[Number(name)] ?? "")
            : (match.groups?.[name] ?? ""),
      );

/// One rule of a person's own, or undefined when `value` is not one.
export function configuredRule(value: unknown, index: number): CommandRule | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const item = value as Record<string, unknown>;
  const label = text(item.label);
  const programs: string[] = [];
  if (Array.isArray(item.program)) {
    for (let i = 0; i < item.program.length; i += 1) {
      const program = item.program[i];
      if (typeof program === "string" && program.trim() !== "") programs.push(program);
    }
  } else if (typeof item.program === "string" && item.program.trim() !== "") {
    programs.push(item.program);
  }
  const source = text(item.match);
  if (!label || (!programs.length && !source)) return undefined;
  let pattern: RegExp | undefined;
  if (source) {
    const compiled = compilePattern(source);
    if (!compiled) return undefined;
    pattern = compiled;
  }
  const link = text(item.link);
  const rule: CommandRule = {
    id: `configured-${index}`,
    icon: text(item.icon) ?? "terminal",
    read: (words) => {
      const line = words.join(" ").slice(0, MATCH_MAX);
      // Without a pattern the whole line is the match (`{0}`).
      const match = pattern ? pattern.exec(line) : line;
      if (match === null) return undefined;
      const said = fill(label, match).trim();
      if (!said) return undefined;
      const url = link ? fill(link, match) : undefined;
      return url && HTTP_URL_RE.test(url) ? { text: said, link: { url } } : { text: said };
    },
  };
  if (programs.length > 0) rule.program = programs;
  return rule;
}

/// The rules a `commandLabels` value lists: presets expanded, rules of one's own compiled, the rest
/// skipped.
const EMPTY_RULES: readonly CommandRule[] = [];

export function configuredCommandRules(value: unknown): readonly CommandRule[] {
  if (!Array.isArray(value) || value.length === 0) return EMPTY_RULES;
  const rules: CommandRule[] = [];
  for (let index = 0; index < value.length; index += 1) {
    const item = value[index];
    if (typeof item === "string") {
      const preset = Object.hasOwn(COMMAND_RULE_PRESETS, item) ? COMMAND_RULE_PRESETS[item] : undefined;
      if (preset) for (let j = 0; j < preset.length; j += 1) rules.push(preset[j]!);
      continue;
    }
    const rule = configuredRule(item, index);
    if (rule) rules.push(rule);
  }
  return rules.length > 0 ? rules : EMPTY_RULES;
}

let lastValue: unknown;
let lastRules: readonly CommandRule[] = EMPTY_RULES;

/// The rules cmux-next.json configures now, compiled once per value the host sends.
export function currentCommandRules(): readonly CommandRule[] {
  const value = chatDisplayValues()[COMMAND_LABELS_KEY];
  if (value !== lastValue) {
    lastValue = value;
    lastRules = configuredCommandRules(value);
  }
  return lastRules;
}
