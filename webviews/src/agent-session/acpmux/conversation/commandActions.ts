// What a shell command did, in words (Leo, 2026-11-07: "it's not just you ran a command. It's that
// you ran a specific thing"): `agent-memory search "x" 2>/dev/null | head -12` reads as Searched
// memory for “x”. The table below is the whole vocabulary; anything it does not list gets no
// meaning and its row shows the command line without plumbing (`cleanCommand`). Only the first step
// of a compound command is named, with an ellipsis for the rest. A tool's own description takes
// precedence; the opened Shell block always shows the whole command.
import type { StringKey, StringValues, Translate } from "../i18n";
import { registerHiddenCacheTrimmer } from "./hiddenStringCache";
import { experimentArm } from "../../../experiments/experiment";
import type { AcpmuxActivity } from "../model";
import { commandLabelLook, type CommandLabelLook } from "./commandLabel.experiment";
import { ROW_WIDTH, shortCommand } from "./shortCommand";
import {
  baseName,
  isAssignmentOnly,
  isSetup,
  mainStep as workingStep,
  shellWords,
  stages,
  substitutions,
  unwrap,
  type Loop,
  type Stage,
} from "./shellSteps";
import { currentCommandRules } from "../session-info/commandLabelSettings";
import { ruleOf, type CommandRule } from "../session-info/commandRules";
import { commandFolder } from "./commandFolder";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// One named action: its string and values, and for a run of them, the bare phrase a group repeats
/// ("Searched memory twice") and the files a read opened.
export type CommandAction = {
  key: StringKey;
  values?: StringValues;
  bare?: StringKey;
  files?: string[];
  /// Steps after the named one, left unnamed.
  more?: boolean;
  /// Named from a loop's passes (`for f in …; do cat "$f"; done`); a call's description comes first
  /// (`commandSaid`).
  loop?: boolean;
};

type Act = Omit<CommandAction, "more" | "loop">;

// Steps and stages (shellSteps.ts).

/// A stage that only trims or reshapes its input: `| head -12`, `| wc -l`, `| sort | uniq`, `| jq .`.
/// `sort -o`, `uniq IN OUT` and `sort --compress-program` can write or run, so they are not filters.
const FILTERS = new Set(["head", "tail", "cut", "wc", "jq", "column", "tr", "nl", "fold", "less", "more"]);
const SORT_WRITE_RE = /^-[A-Za-z]*o|^--output|^--compress-program/;
const INVERT_FLAG_RE = /^-[A-Za-z]*v[A-Za-z]*$/;
const SED_PRINT_LINE_RE = /^(?:\d+(?:,\d+)?|\$)p$/;
const RG_PRE_RE = /^--pre(?:=|$)/;

function isFilter(stage: Stage): boolean {
  if (stage.writes) return false;
  const words = stage.words;
  const name = baseName(words[0]!.text);
  if (FILTERS.has(name)) return true;
  if (name === "cat") return words.length === 1;
  if (name === "sort") {
    for (let i = 1; i < words.length; i += 1) {
      if (SORT_WRITE_RE.test(words[i]!.text)) return false;
    }
    return true;
  }
  if (name === "uniq") {
    let positionals = 0;
    for (let i = 1; i < words.length; i += 1) {
      const arg = words[i]!.text;
      if (!arg.startsWith("-") || arg === "-") {
        positionals += 1;
        if (positionals >= 2) return false;
      }
    }
    return true;
  }
  if (name === "grep" || name === "rg") {
    for (let i = 0; i < words.length; i += 1) {
      if (INVERT_FLAG_RE.test(words[i]!.raw)) return true;
    }
    return false;
  }
  // `| sed -n '1,360p'`: prints lines only.
  if (name === "sed") return words.length === 3 && words[1]!.raw === "-n" && SED_PRINT_LINE_RE.test(words[2]!.text);
  return false;
}

/// A later pipeline stage that only reads and prints part of its input, so the label comes from the
/// first stage (`commandAction`): filters, any grep, print-only `sed`/`awk`. `tee`, `xargs`, shells,
/// file writes or unknown programs may write or run, so the line stays.
function passesThrough(stage: Stage): boolean {
  if (stage.writes) return false;
  const words = stage.words;
  const name = baseName(words[0]!.text);
  if (isFilter(stage) || name === "grep" || name === "egrep" || name === "fgrep") return true;
  // `rg --pre CMD` runs CMD on every file.
  if (name === "rg") {
    for (let i = 1; i < words.length; i += 1) {
      if (RG_PRE_RE.test(words[i]!.text)) return false;
    }
    return true;
  }
  if (name === "sed" || name === "awk") {
    const rest: string[] = [];
    for (let i = 1; i < words.length; i += 1) rest.push(words[i]!.text);
    return name === "sed" ? sedPrintsOnly(rest) : awkPrintsOnly(rest);
  }
  return false;
}

/// One sed command that only prints, deletes or substitutes: optional address, then `p`, `d`, `q`,
/// `=`, `n`, `N`, `P`, `D`, `{`/`}`, or `s///` with flags g, p, i, I, m, M and a count. `w`, `W`,
/// `r`, `R`, `e` and the `s///w`/`s///e` flags write or run, so they never pass; nor does anything
/// unreadable.
const SED_ADDRESS = String.raw`(?:\d+|\$|/(?:[^/\\]|\\.)*/[IM]*)(?:\s*,\s*(?:\d+|\$|/(?:[^/\\]|\\.)*/[IM]*|[+~]\d+))?`;
const SED_PLAIN = new RegExp(String.raw`^(?:${SED_ADDRESS})?\s*!?\s*(?:[pdqQ=nNPDgGhHxl{}]|[qQ]\s*\d+)?$`);
const SED_SUB = new RegExp(String.raw`^(?:${SED_ADDRESS})?\s*!?\s*s(.)`);
function sedCommandPrintsOnly(command: string): boolean {
  const text = command.trim();
  if (SED_PLAIN.test(text)) return true;
  const sub = SED_SUB.exec(text);
  if (!sub) return false;
  const delim = sub[1]!;
  if (delim === "\\" || delim === "\n") return false;
  // Skip pattern and replacement (honouring escapes), then read the flags.
  let i = sub[0].length;
  for (let part = 0; part < 2; part += 1) {
    while (i < text.length && text[i] !== delim) i += text[i] === "\\" ? 2 : 1;
    if (i >= text.length) return false;
    i += 1;
  }
  return /^[gpiImM0-9]*$/.test(text.slice(i));
}
function sedPrintsOnly(args: string[]): boolean {
  const scripts: string[] = [];
  let positional = false;
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i]!;
    if (arg === "-e" || arg === "--expression") scripts.push(args[(i += 1)] ?? "");
    else if (arg.startsWith("--expression=")) scripts.push(arg.slice("--expression=".length));
    else if (/^-[nEr]+$/.test(arg) || ["--quiet", "--silent", "--regexp-extended", "-u", "--unbuffered"].includes(arg))
      continue;
    // -i edits in place, -f reads a script this cannot see, -s/-z and the rest change nothing here
    // but are rare enough to keep the line.
    else if (arg.startsWith("-")) return false;
    else if (!positional && scripts.length === 0) {
      scripts.push(arg);
      positional = true;
    }
  }
  if (scripts.length === 0) return false;
  // Split on `;` and newlines; a `;` inside a substitution makes a part unreadable, which keeps the line.
  for (let s = 0; s < scripts.length; s += 1) {
    const script = scripts[s]!;
    let start = 0;
    for (let i = 0; i <= script.length; i += 1) {
      if (i === script.length || script.charCodeAt(i) === 59 || script.charCodeAt(i) === 10) {
        if (!sedCommandPrintsOnly(script.slice(start, i))) return false;
        start = i + 1;
      }
    }
  }
  return true;
}

const AWK_FV_FLAG_RE = /^-[Fv]./;
const AWK_UNSAFE_RE = /[>|]|system\s*\(|getline|@include|@load/;
const WHITESPACE_RUN_RE = /\s+/g;
const SHELL_META_RE = /[$`(]/;
const DIGITS_RE = /^\d+$/;
const GIT_DRY_RUN_FLAG_RE = /^-[a-zA-Z]*n[a-zA-Z]*$/;
const CURL_CONFIG_ATTACHED_RE = /^-K./;
const FETCH_URL_RE = /^(?:https?:\/\/|localhost[:/]|[\w-]+(?:\.[\w-]+)+[:/])/;

/// An awk program that only prints to its stream: no `>`/`|` (also rules out comparisons), no
/// system(), getline, `-f` or gawk `-i inplace`. Only -F and -v flags pass.
function awkPrintsOnly(args: string[]): boolean {
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i]!;
    if (arg === "-F" || arg === "-v") i += 1;
    else if (AWK_FV_FLAG_RE.test(arg)) continue;
    else if (arg.startsWith("-")) return false;
    else if (AWK_UNSAFE_RE.test(arg)) return false;
  }
  return true;
}

/// Code run inside a word (`$(…)`, backticks, `<(…)`): the table cannot say what it did.
const RUNS_INSIDE = /\$\(|`|[<>]\(/;

/// The step that names the command (shellSteps.ts `mainStep`) and whether steps follow it. A pure
/// assignment names the command its `$(…)` runs (`K=$(pin.sh key | tail -1)` ran pin.sh). `vars`
/// holds earlier assignments' names as a hint (`V=$(ls *.mov)`: `*.mov`); `values` holds those the
/// line spells out whole (`F=docs/a.md`).
const EMPTY_VARS: ReadonlyMap<string, string[]> = new Map();
const EMPTY_VALUES: ReadonlyMap<string, string> = new Map();
const EMPTY_RULES: readonly CommandRule[] = [];

type WorkingStepResult = ReturnType<typeof workingStep>;

type ParsedCommand = {
  working: WorkingStepResult;
  step: string;
  more: boolean;
  vars: ReadonlyMap<string, string[]>;
  values: ReadonlyMap<string, string>;
  bodies: string[];
  loops: Loop[];
  stages?: readonly Stage[];
  workingStages?: readonly Stage[];
  runsInside?: boolean;
};

const PARSED_KEPT = 64;
export const COMMAND_CACHE_MAX_CHARS = 16_384;
const PARSED_MAX_CHARS = 256_000;
const ACTIONS_MAX_CHARS = 512_000;
const LINES_MAX_CHARS = 512_000;
const parsedCommands = new Map<string, ParsedCommand>();
let parsedCommandsChars = 0;

function parsedCommand(command: string): ParsedCommand {
  const cacheable = command.length <= COMMAND_CACHE_MAX_CHARS;
  if (cacheable) {
    const cached = parsedCommands.get(command);
    if (cached !== undefined) {
      parsedCommands.delete(command);
      parsedCommands.set(command, cached);
      return cached;
    }
  }
  const working = workingStep(command);
  let { step, more, bodies } = working;
  const { before, loops } = working;
  // A timed wait is part of what ran even if the parser treats it as setup; keep both.
  if (!more && before.length > 0) {
    for (let i = 0; i < before.length; i += 1) {
      const part = before[i]!;
      if (!part.includes("sleep")) continue;
      const first = stages(part)[0];
      const words = first ? first.words.map((word) => word.text) : [];
      if (baseName(unwrap(words)[0] ?? "") === "sleep") {
        more = true;
        break;
      }
    }
  }
  let vars: Map<string, string[]> | undefined;
  let values: Map<string, string> | undefined;
  for (let i = 0; i < before.length; i += 1) {
    const earlier = before[i]!;
    if (isAssignmentOnly(earlier)) {
      vars ??= new Map();
      values ??= new Map();
      assigned(earlier, vars, values);
    }
  }
  for (let depth = 0; depth < 4 && isAssignmentOnly(step); depth += 1) {
    const stepWords = shellWords(step);
    let inner: string | undefined;
    for (let i = 0; i < stepWords.length; i += 1) {
      const word = stepWords[i]!;
      if (word === "|") continue;
      const foundSubs = substitutions(word.raw);
      if (foundSubs && foundSubs.length > 0) {
        inner = foundSubs[0];
        break;
      }
    }
    if (!inner) break;
    const found = workingStep(inner);
    if (!found.step) break;
    step = found.step;
    more ||= found.more;
    bodies = found.bodies;
  }
  const entry: ParsedCommand = {
    working,
    step,
    more,
    vars: vars ?? EMPTY_VARS,
    values: values ?? EMPTY_VALUES,
    bodies,
    loops,
  };
  if (cacheable) {
    parsedCommands.set(command, entry);
    parsedCommandsChars += command.length;
    while (parsedCommands.size > PARSED_KEPT || (parsedCommands.size > 1 && parsedCommandsChars > PARSED_MAX_CHARS)) {
      const oldest = parsedCommands.keys().next().value;
      if (oldest === undefined) break;
      parsedCommands.delete(oldest);
      parsedCommandsChars = Math.max(0, parsedCommandsChars - oldest.length);
    }
  }
  return entry;
}

function parsedStages(entry: ParsedCommand): readonly Stage[] {
  return (entry.stages ??= stages(entry.step));
}

function workingStagesOf(entry: ParsedCommand): readonly Stage[] {
  if (entry.workingStages !== undefined) return entry.workingStages;
  if (entry.working.step === entry.step) {
    entry.workingStages = parsedStages(entry);
  } else {
    entry.workingStages = stages(entry.working.step);
  }
  return entry.workingStages;
}

function stepRunsInside(entry: ParsedCommand): boolean {
  if (entry.runsInside === undefined) {
    const step = entry.step;
    entry.runsInside =
      step.indexOf("$(") >= 0 || step.indexOf("`") >= 0 || step.indexOf("<(") >= 0 || step.indexOf(">(") >= 0;
  }
  return entry.runsInside;
}

/// Number of stages kept after dropping trailing pass-through filter stages (without mutating `parts`).
function effectiveStageCount(parts: readonly Stage[]): number {
  let count = parts.length;
  while (count > 1 && isFilter(parts[count - 1]!)) count -= 1;
  return count;
}

function mainStep(command: string): ParsedCommand {
  return parsedCommand(command);
}

/// Files an assignment's value names: a path (`F=a/b.json`) or the paths its `$(…)` command names
/// (`V=$(ls "…/0/"*.mov)`). Only a fully typed value is known: `F=$(cat pointer.txt)` holds what
/// pointer.txt says, not the file.
function assigned(step: string, vars: Map<string, string[]>, values: Map<string, string>) {
  for (const word of shellWords(step)) {
    if (word === "|") continue;
    const at = word.text.indexOf("=");
    const name = word.text.slice(0, at);
    const inner = substitutions(word.raw)?.[0];
    values.delete(name);
    if (inner !== undefined) {
      const first = stages(workingStep(inner).step)[0];
      const args = first ? unwrap(first.words.map((part) => part.text)).slice(1) : [];
      const paths: string[] = [];
      for (let i = 0; i < args.length; i += 1) {
        const arg = args[i]!;
        if (isPathlike(arg)) paths.push(baseName(arg));
      }
      vars.set(name, paths);
    } else {
      const value = word.text.slice(at + 1);
      if (isPathlike(value)) vars.set(name, [baseName(value)]);
      // `F=$HOME/a`, `F=*.md`, `F=\`…\``: the shell's to fill in, not the line's.
      if (value && !/[$`*?[]/.test(word.raw.slice(word.raw.indexOf("=") + 1))) values.set(name, value);
    }
  }
}

/// A multi-step line as a row draws it: first line only (a heredoc body never shows), no leading
/// `cd`, whitespace collapsed, "…" when lines follow.
const HEREDOC_MARKER_RE = /(?<!<)<<-?(?!<)\s*['"]?[A-Za-z_]+/;

function wholeLine(command: string): string {
  const trimmed = commandFolder(command).rest.trim();
  const nl = trimmed.indexOf("\n");
  const first = nl < 0 ? trimmed : trimmed.slice(0, nl);
  // A heredoc marker starts non-command text (`python3 - <<'PY'`): the line ends there.
  const marker = first.search(HEREDOC_MARKER_RE);
  const line = (marker >= 0 ? first.slice(0, marker) : first).replace(WHITESPACE_RUN_RE, " ").trim();
  // `trimmed` has no trailing whitespace, so any newline guarantees non-empty text after it.
  return marker >= 0 || nl >= 0 ? `${line}…` : line;
}

/// The command as a row draws it when the table does not name it: one step without output
/// redirects or trailing filters ("make -j8 2>&1 | tail -20" is "make -j8"). Multi-step lines read
/// whole (no leading `cd`, whitespace collapsed) and the row's CSS ellipsis cuts overflow, with no
/// "…" for hidden steps (Lucas, 2026-11-14: "the ... is fine as long as the text runs out of screen").
export function cleanCommand(command: string): string {
  const parsed = parsedCommand(command);
  if (parsed.more) return wholeLine(command);
  const parts = parsedStages(parsed);
  const count = effectiveStageCount(parts);
  if (count === 0) return parsed.step;
  if (count === 1) return shownWords(parts[0]!, true).join(" ") || parsed.step;
  const rendered: string[] = [];
  for (let i = 0; i < count; i += 1) rendered.push(shownWords(parts[i]!, i === 0).join(" "));
  return rendered.join(" | ") || parsed.step;
}

const HEREDOC_WORD_RE = /^<<(?!<)/;
const VAR_REF_RE = /^\$\{?([A-Za-z_]\w*)\}?$/;
const MARKER_WORD_RE = /^[A-Za-z_][\w.-]*$/;
const PATHLIKE_GLOB_RE = /[*?]/;
const PATHLIKE_PREFIX_RE = /^(?:\/|\.{1,2}\/|~\/)/;
const PATHLIKE_EXT_RE = /[^./]\.[A-Za-z0-9]{1,10}$/;
const SUBCOMMAND_WORD_RE = /^[a-z][a-z_-]*$/;

/// Zero-allocation scanner equivalent to `/(["'])([^"'\n]{1,200})\1/g`: skips quoted literals
/// without a `.` before slicing, and returns on the first matching data/code file path.
function firstDataFileInCode(code: string): string | undefined {
  const len = code.length;
  for (let i = 0; i < len; i += 1) {
    const q = code.charCodeAt(i);
    if (q !== 34 /* " */ && q !== 39 /* ' */) continue;
    const other = q === 34 ? 39 : 34;
    const limit = Math.min(len, i + 202);
    let hasDot = false;
    let j = i + 1;
    let matched = false;
    while (j < limit) {
      const ch = code.charCodeAt(j);
      if (ch === q) {
        if (j > i + 1 && j - (i + 1) <= 200) {
          matched = true;
          if (hasDot) {
            const text = code.slice(i + 1, j);
            if (isPathlike(text) && !text.includes("://") && DATA_FILE.test(text)) {
              return baseName(text);
            }
          }
          i = j;
        } else {
          i = j - 1;
        }
        break;
      }
      if (ch === other) {
        i = j - 1;
        break;
      }
      if (ch === 10 /* \n */) {
        i = j;
        break;
      }
      if (ch === 46 /* . */) hasDot = true;
      j += 1;
    }
    if (!matched && j === limit) {
      // No quote or newline in `i+1 .. limit-1`; none of those offsets can start a match.
      i = limit - 1;
    }
  }
  return undefined;
}

/// A stage's words as a row draws them: the first stage without assignments and wrappers before
/// the program (`timeout 60`, `FOO=1`); multi-line code as its first line and an ellipsis.
function shownWords(stage: Stage, first: boolean): string[] {
  let drop = first ? stage.words.length - unwrap(stage.words.map((word) => word.text)).length : 0;
  const out: string[] = [];
  let marker = false;
  for (const part of stage.shown) {
    if (part.word && drop > 0) {
      drop -= 1;
      continue;
    }
    // A heredoc marker says nothing; its body is not on the line.
    if (marker || (part.word && part.raw.charCodeAt(0) === 60 && HEREDOC_WORD_RE.test(part.raw))) {
      marker = !marker && (part.raw === "<<" || part.raw === "<<-");
      continue;
    }
    let raw = part.word && out.length === 0 && first ? programWord(part.raw) : part.raw;
    if (raw.includes("\n")) raw = firstLine(raw);
    out.push(raw);
  }
  return out;
}

/// `./scripts/web-lint.sh` reads `web-lint.sh`; a quoted path its last part.
function programWord(raw: string): string {
  if (SHELL_META_RE.test(raw)) return raw;
  const first = raw.charCodeAt(0);
  const bare =
    raw.length >= 2 && (first === 34 || first === 39) && raw.charCodeAt(raw.length - 1) === first
      ? raw.slice(1, -1)
      : raw;
  return bare.includes("/") ? baseName(bare) : raw;
}

/// A multi-line word (inline script): its first line and an ellipsis.
function firstLine(raw: string): string {
  const firstCode = raw.charCodeAt(0);
  const quote = firstCode === 34 || firstCode === 39 ? raw[0]! : "";
  const body = quote ? raw.slice(1, raw.endsWith(quote) ? -1 : undefined) : raw;
  let line = "";
  let start = 0;
  const len = body.length;
  while (true) {
    const nl = body.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const part = body.slice(start, end).trim();
    if (part) {
      line = part;
      break;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return `${quote}${line}…${quote}`;
}

// A script fed to an interpreter.

/// Interpreters by the language a row names (proper names, same in every language).
const LANGUAGES: Record<string, string> = {
  python: "Python",
  python3: "Python",
  node: "Node.js",
  deno: "Deno",
  bun: "Bun",
  ruby: "Ruby",
  perl: "Perl",
  php: "PHP",
  bash: "Bash",
  sh: "sh",
  zsh: "zsh",
};

/// A file a script names in a string literal: a path, or a name with a data or code suffix.
const DATA_FILE =
  /\.(?:jsonl?|txt|md|csv|tsv|log|ya?ml|toml|xcstrings|strings|plist|py|[cm]?[jt]sx?|swift|rs|go|rb|sh|png|jpe?g|gif|webp|mov|mp4|webm|html?|css|sqlite|db|xml|diff|patch)$/i;

/// A script an interpreter runs from a heredoc, here-string or multi-line `-c`/`-e`, and the first
/// file it names: an argument (`"$F"` as its assignment's file), else a path in its strings. Leo,
/// 2026-11-07, on `python3 - <<'EOF'`: "it's just weird, um, that it just says EOF". Reads as a
/// script, never as what it might do.
export function inlineScript(command: string): { language: string; file?: string; more: boolean } | undefined {
  const parsed = parsedCommand(command);
  const parts = parsedStages(parsed);
  if (effectiveStageCount(parts) !== 1) return undefined;
  const stage = parts[0];
  if (!stage || stage.writes) return undefined;
  const texts = stage.words.map((word) => word.text);
  const lead = texts.length - unwrap(texts).length;
  const program = texts[lead];
  const language = program ? LANGUAGES[baseName(program)] : undefined;
  if (!language) return undefined;
  let code: string | undefined;
  const args: string[] = [];
  const words = stage.words;
  for (let i = lead + 1; i < words.length; i += 1) {
    const word = words[i]!;
    if (word.raw.charCodeAt(0) === 60 && HEREDOC_WORD_RE.test(word.raw)) {
      code ??= parsed.bodies[0] ?? "";
      if (word.raw === "<<" || word.raw === "<<-") i += 1;
    } else if (word.raw.startsWith("<<<")) {
      code ??= word.raw === "<<<" ? (words[(i += 1)]?.text ?? "") : word.text.slice(3);
    } else if ((word.raw === "-c" || word.raw === "-e" || word.raw === "--eval") && words[i + 1]?.text.includes("\n")) {
      code ??= words[(i += 1)]!.text;
    } else if (word.text !== "-" && word.text.charCodeAt(0) !== 45 /* - */) args.push(word.text);
  }
  if (code === undefined) return undefined;
  let file: string | undefined;
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i]!;
    const ref = arg.charCodeAt(0) === 36 /* $ */ ? VAR_REF_RE.exec(arg)?.[1] : undefined;
    if (ref) {
      const mapped = parsed.vars.get(ref);
      if (mapped && mapped.length > 0) {
        file = mapped[0];
        break;
      }
    } else if (isPathlike(arg)) {
      file = baseName(arg);
      break;
    }
  }
  if (file === undefined && code.length > 0 && code.indexOf(".") >= 0) {
    file = firstDataFileInCode(code);
  }
  return { language, ...(file ? { file } : {}), more: parsed.more };
}

/// "Ran a Python script on als.json": the script's words under the row's verb. A running row uses
/// the noun alone, capitalized (Leo, 2026-11-23: "running" doesn't need text).
export function scriptSaid(t: Translate, command: string, running = false): string | undefined {
  const noun = scriptNoun(t, command);
  if (!noun) return undefined;
  if (running) return noun.slice(0, 1).toLocaleUpperCase() + noun.slice(1);
  return t("tools.ranCommand", { command: noun });
}

/// The live line's words for a script, without a running-state verb (Thinking.tsx adds "Ran" after
/// it finishes).
export function scriptNoun(t: Translate, command: string): string | undefined {
  const script = inlineScript(command);
  if (!script) return undefined;
  const noun = script.file
    ? t("command.scriptOn", { language: script.language, file: script.file })
    : t("command.script", { language: script.language });
  // Steps after the script: the line reads whole ("Ran <line>").
  return script.more ? undefined : noun;
}

/// `cat > notes.md <<'EOF'`, `tee notes.md <<EOF`: a heredoc or here-string written to one file,
/// "Wrote notes.md". An append (`>>`, `tee -a`) or a second file reads as its line.
function heredocWrite(stage: Stage): Act | undefined {
  let hasInput = false;
  for (let i = 0; i < stage.words.length; i += 1) {
    const raw = stage.words[i]!.raw;
    if (raw.charCodeAt(0) === 60 && (raw.startsWith("<<<") || HEREDOC_WORD_RE.test(raw))) {
      hasInput = true;
      break;
    }
  }
  if (!hasInput) return undefined;
  const texts: string[] = [];
  for (let i = 0; i < stage.words.length; i += 1) texts.push(stage.words[i]!.text);
  const unwrapped = unwrap(texts);
  const name = baseName(unwrapped[0] ?? "");
  let file: string | undefined;
  if (name === "cat" && stage.targets.length === 1) {
    let allCatPlain = true;
    for (let i = 1; i < unwrapped.length; i += 1) {
      const arg = unwrapped[i]!;
      if (arg.startsWith("<<")) continue;
      if (arg !== "-" && !isMarker(arg)) {
        allCatPlain = false;
        break;
      }
    }
    if (allCatPlain) file = stage.targets[0]!.append ? undefined : stage.targets[0]!.path;
  } else if (name === "tee" && !stage.writes) {
    let teeTarget: string | undefined;
    let plainCount = 0;
    for (let i = 1; i < unwrapped.length; i += 1) {
      const arg = unwrapped[i]!;
      if (arg.startsWith("<<")) continue;
      plainCount += 1;
      if (plainCount === 1) teeTarget = arg;
      else break;
    }
    if (plainCount === 1 && teeTarget && !teeTarget.startsWith("-")) file = teeTarget;
  }
  return file ? { key: "tools.wrote.file", values: { file: baseName(file) } } : undefined;
}

/// A heredoc's end word alone (`<< 'EOF'` splits into `<<` and `EOF`).
const isMarker = (word: string) => MARKER_WORD_RE.test(word) && word === word.toUpperCase();

// A pipeline the table does not name.

/// Interpreters: with `-c`, `-e` or a heredoc their words are code, not arguments.
const INTERPRETERS = new Set(["python", "python3", "node", "ruby", "perl", "bash", "sh", "zsh", "deno", "bun", "php"]);

function runsCode(stage: Stage): boolean {
  for (let i = 0; i < stage.words.length; i += 1) {
    const raw = stage.words[i]!.raw;
    if (raw.includes("\n") || raw.startsWith("<<")) return true;
  }
  const unwrapped = unwrap(stage.words.map((word) => word.text));
  const program = unwrapped[0];
  if (!program || !INTERPRETERS.has(baseName(program))) return false;
  for (let i = 1; i < unwrapped.length; i += 1) {
    const arg = unwrapped[i]!;
    if (arg === "-c" || arg === "-e" || arg === "--eval" || arg === "-") return true;
  }
  return false;
}

/// A path, file or glob: `/x/y`, `./a`, `~/b`, `a.json`, `*.mov`.
function isPathlike(word: string): boolean {
  if (!word) return false;
  const first = word.charCodeAt(0);
  if (first === 45 /* - */ || first === 123 /* { */ || first === 91 /* [ */ || first === 60 /* < */) return false;
  if (word.includes("\n") || word.includes("://")) return false;
  return PATHLIKE_GLOB_RE.test(word) || PATHLIKE_PREFIX_RE.test(word) || PATHLIKE_EXT_RE.test(word);
}

/// A stage's program and subcommand words (`acpmux ls`, `lane-gh call get`, `ffmpeg`).
function stageName(stage: Stage): { name: string; args: string[] } {
  const [program = "", ...args] = unwrap(stage.words.map((word) => word.text));
  const name = [baseName(program)];
  let at = 0;
  if (!INTERPRETERS.has(name[0]!))
    while (at < 2 && at < args.length && SUBCOMMAND_WORD_RE.test(args[at]!)) name.push(args[at++]!);
  return { name: name.join(" "), args: args.slice(at) };
}

/// A pipeline into code the table cannot read (`ffmpeg … | python3 -c "…"`): its programs and the
/// files they ran on ("ffmpeg → python3", "*.mov"); `$V` reads as its assignment's files. Undefined
/// for any other line.
export function pipelineSummary(command: string): { programs: string; files: string[]; more: boolean } | undefined {
  const parsed = parsedCommand(command);
  const parts = parsedStages(parsed);
  const count = effectiveStageCount(parts);
  if (count < 2) return undefined;
  let anyCode = false;
  for (let i = 0; i < count; i += 1) {
    if (runsCode(parts[i]!)) {
      anyCode = true;
      break;
    }
  }
  if (!anyCode) return undefined;
  const files: string[] = [];
  const names: string[] = [];
  for (let s = 0; s < count; s += 1) {
    const stage = parts[s]!;
    const { name, args } = stageName(stage);
    const code = runsCode(stage);
    for (let i = 0; i < args.length; i += 1) {
      const arg = args[i]!;
      if (code && (arg === "-c" || arg === "-e" || arg === "--eval")) {
        i += 1;
        continue;
      }
      const ref = arg.charCodeAt(0) === 36 /* $ */ ? VAR_REF_RE.exec(arg)?.[1] : undefined;
      const found = ref ? (parsed.vars.get(ref) ?? []) : isPathlike(arg) ? [baseName(arg)] : [];
      for (const file of found) if (!files.includes(file)) files.push(file);
    }
    names.push(name);
  }
  return { programs: names.join(" → "), files, more: parsed.more };
}

// Arguments.

/// Flags and positionals. `values` lists flags taking the next word as value; `--x=y` and anything
/// after `--` are handled for every program.
function parse(words: readonly string[], values: readonly string[] = []) {
  const hasValueFlags = values.length > 0;
  const flags = new Map<string, string | true>();
  const positional: string[] = [];
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i]!;
    if (word === "--") {
      for (let j = i + 1; j < words.length; j += 1) positional.push(words[j]!);
      break;
    }
    if (word.charCodeAt(0) === 45 && word.length > 1) {
      const at = word.charCodeAt(1) === 45 ? word.indexOf("=", 2) : -1;
      if (at >= 0) {
        flags.set(word.slice(0, at), word.slice(at + 1));
      } else if (hasValueFlags && i + 1 < words.length && values.includes(word)) {
        flags.set(word, words[(i += 1)]!);
      } else {
        flags.set(word, true);
      }
    } else positional.push(word);
  }
  const has = (...names: string[]) => names.some((name) => flags.has(name));
  const value = (...names: string[]) => {
    for (const name of names) {
      const found = flags.get(name);
      if (typeof found === "string") return found;
    }
    return undefined;
  };
  return { positional, has, value };
}

/// Quoted words (search, commit message): one line, at most 80 characters so the closing quote
/// shows. Paths and names are never cut; the row's CSS ellipsis does that.
const oneLine = (text: string) => text.replace(WHITESPACE_RUN_RE, " ").trim();

function subject(text: string): string {
  const line = text.replace(WHITESPACE_RUN_RE, " ").trim();
  return line.length > 80 ? `${line.slice(0, 79).trimEnd()}…` : line;
}

/// `#42` for a number, else as typed (a branch, a URL).
const numbered = (value: string) => (DIGITS_RE.test(value) ? `#${value}` : oneLine(value));

const read = (files: readonly string[]): Act | undefined =>
  files.length === 0
    ? undefined
    : files.length === 1
      ? { key: "command.read", values: { file: baseName(files[0]!) }, files: [...files] }
      : {
          key: "command.readFiles",
          values: { n: files.length, files: uniqueBaseNames(files) },
          files: [...files],
        };

function uniqueBaseNames(files: readonly string[]): string {
  if (files.length === 0) return "";
  const first = baseName(files[0]!);
  if (files.length === 1) return first;
  if (files.length === 2) {
    const second = baseName(files[1]!);
    return second === first ? first : `${first}, ${second}`;
  }
  const seen = new Set<string>([first]);
  let out = first;
  for (let i = 1; i < files.length; i += 1) {
    const name = baseName(files[i]!);
    if (seen.has(name)) continue;
    seen.add(name);
    out += `, ${name}`;
  }
  return out;
}

const search = (pattern: string | undefined): Act | undefined =>
  pattern
    ? { key: "command.searched", values: { pattern: subject(pattern) }, bare: "command.bare.searched" }
    : undefined;

const listed = (path: string | undefined): Act =>
  !path || path === "." || path === "./"
    ? { key: "command.listedFiles", bare: "command.listedFiles" }
    : { key: "command.listed", values: { path: oneLine(path) }, bare: "command.listedFiles" };

/// The folder `find` lists: its first argument after symlink options (-H, -L, -P, -D x, -Olevel)
/// unless that is a predicate (`-name`, `(`, `!`); else the current folder.
function findRoot(args: string[]): string | undefined {
  let at = 0;
  while (/^-([HLP]|O\d*)$/.test(args[at] ?? "") || args[at] === "-D") at += args[at] === "-D" ? 2 : 1;
  const root = args[at];
  return root && !/^[-(!)]/.test(root) ? root : undefined;
}

const ranScript = (script: string): Act => ({ key: "tools.ranCommand", values: { command: baseName(script) } });

// The table: program, then subcommand, to a verb and main argument.

type Rule = (args: string[]) => Act | undefined;

const GIT: Record<string, Rule> = {
  status: () => ({ key: "command.git.status" }),
  diff: () => ({ key: "command.git.diff" }),
  log: () => ({ key: "command.git.log" }),
  show: (args) => {
    const ref = parse(args).positional[0];
    if (!ref) return { key: "command.git.show", values: { target: "HEAD" } };
    const at = ref.indexOf(":");
    return at >= 0 && at < ref.length - 1
      ? read([ref.slice(at + 1)])
      : { key: "command.git.show", values: { target: oneLine(ref) } };
  },
  add: (args) => {
    const { positional, has } = parse(args);
    if (has("-A", "--all", "-u", "--update") || positional.includes(".") || !positional.length)
      return { key: "command.git.addAll" };
    let paths = baseName(positional[0]!);
    for (let i = 1; i < positional.length; i += 1) paths += `, ${baseName(positional[i]!)}`;
    return { key: "command.git.add", values: { paths } };
  },
  commit: (args) => {
    const message = parse(args, ["-m", "--message", "-F", "-C", "-c", "--author", "--date"]).value("-m", "--message");
    return message
      ? {
          key: "command.git.commitMessage",
          values: { message: subject(message.includes("\n") ? message.slice(0, message.indexOf("\n")) : message) },
        }
      : { key: "command.git.commit" };
  },
  push: (args) => {
    // A push that deletes or rewrites says so (`:ref`, `--delete`, `+ref`, `--force`); one touching
    // several or all refs (`--mirror`, `--all`, `--prune`) reads as its line.
    const { positional, has } = parse(args, ["-o", "--push-option", "--repo", "--receive-pack", "--exec"]);
    const dryRun = has("--dry-run") || args.some((arg) => GIT_DRY_RUN_FLAG_RE.test(arg));
    if (dryRun || has("--mirror", "--all", "--tags", "--prune") || positional.length > 2) return undefined;
    const ref = positional[1];
    let branch: string | undefined;
    if (ref !== undefined) {
      let b = ref.slice(ref.lastIndexOf(":") + 1);
      if (b.charCodeAt(0) === 43) b = b.slice(1);
      if (b.startsWith("refs/heads/")) b = b.slice(11);
      branch = b;
    }
    if (has("-d", "--delete") || ref?.startsWith(":"))
      return branch ? { key: "command.git.deleteRemoteBranch", values: { branch } } : undefined;
    const force = ref?.startsWith("+") || has("-f", "--force", "--force-with-lease", "--force-if-includes");
    if (force)
      return branch ? { key: "command.git.forcePushBranch", values: { branch } } : { key: "command.git.forcePush" };
    return branch ? { key: "command.git.pushBranch", values: { branch } } : { key: "command.git.push" };
  },
  checkout: (args) => switchTo(args, ["-b", "-B"]),
  switch: (args) => switchTo(args, ["-c", "-C", "--create"]),
  rebase: (args) => {
    const { positional, has } = parse(args, ["--onto", "-s", "--strategy", "-X"]);
    if (has("--continue", "--abort", "--skip", "--quit", "--edit-todo")) return undefined;
    const onto = parse(args, ["--onto"]).value("--onto") ?? positional[0];
    return onto ? { key: "command.git.rebase", values: { ref: oneLine(onto) } } : undefined;
  },
  merge: (args) => {
    const { positional, has } = parse(args, ["-m", "-s", "--strategy", "-X"]);
    if (has("--continue", "--abort", "--quit") || !positional[0]) return undefined;
    return { key: "command.git.merge", values: { ref: oneLine(positional.join(", ")) } };
  },
  fetch: () => ({ key: "command.git.fetch" }),
  pull: () => ({ key: "command.git.pull" }),
  branch: (args) => {
    const { positional, has } = parse(args);
    return positional.length || has("-d", "-D", "-m", "-M", "-c", "-C", "--delete", "--move", "--copy")
      ? undefined
      : { key: "command.git.branches" };
  },
};

/// A path where a branch would be (`.`, `./src`, `*.ts`): checkout restores files from it.
const PATHLIKE = /^(?:\.{1,2}(?:\/|$)|\/)|[*?[]/;

function switchTo(args: string[], create: string[]): Act | undefined {
  const { positional, value, has } = parse(args, create);
  // A checkout or switch that discards local changes reads as its line.
  if (has("-f", "--force", "--discard-changes", "-m", "--merge", "--overwrite-ignore")) return undefined;
  const made = value(...create);
  if (made) return { key: "command.git.newBranch", values: { branch: made } };
  if (args.includes("--") || positional.length !== 1 || PATHLIKE.test(positional[0]!)) return undefined;
  return { key: "command.git.switch", values: { branch: positional[0]! } };
}

/// gh's subcommands; `-R`/`--repo` takes the repository.
const GH_VALUES = ["-R", "--repo", "--json", "-q", "--jq", "-t", "--template", "-L", "--limit", "-s", "--state"];
const ghTarget = (args: string[]) =>
  parse(args, [
    ...GH_VALUES,
    "-b",
    "--branch",
    "--title",
    "--body",
    "--body-file",
    "-B",
    "--base",
    "-H",
    "--head",
    "--label",
    "-l",
    "--author",
    "-A",
    "--match-head-commit",
    "-w",
    "--workflow",
    "-j",
    "--job",
    "-u",
    "--user",
  ]).positional[0];

const GH: Record<string, Record<string, Rule>> = {
  pr: {
    view: (args) => target("command.gh.prView", "pr", ghTarget(args)),
    list: () => ({ key: "command.gh.prList" }),
    checks: (args) => target("command.gh.prChecks", "pr", ghTarget(args)),
    diff: (args) => target("command.gh.prDiff", "pr", ghTarget(args)),
    // `--auto` only schedules a merge and `--disable-auto` cancels one: neither merged, so the line
    // stays. So does a merge that deletes the branch or overrides the rules.
    merge: (args) =>
      args.some(
        (arg) => /^--(?:auto|disable-auto)(?:=|$)/.test(arg) || ["-d", "--delete-branch", "--admin"].includes(arg),
      )
        ? undefined
        : target("command.gh.prMerge", "pr", ghTarget(args)),
    create: () => ({ key: "command.gh.prCreate" }),
  },
  issue: {
    view: (args) => target("command.gh.issueView", "issue", ghTarget(args)),
    list: () => ({ key: "command.gh.issueList" }),
  },
  run: {
    view: (args) => {
      const id = ghTarget(args);
      return id ? { key: "command.gh.runView", values: { run: oneLine(id) } } : undefined;
    },
    list: () => ({ key: "command.gh.runList" }),
  },
};

function target(key: StringKey, name: string, value: string | undefined): Act | undefined {
  return value ? { key, values: { [name]: numbered(value) } } : undefined;
}

const RG_VALUES = [
  "-e",
  "--regexp",
  "-f",
  "--file",
  "-g",
  "--glob",
  "--iglob",
  "-t",
  "--type",
  "-T",
  "--type-not",
  "-A",
  "-B",
  "-C",
  "--context",
  "--after-context",
  "--before-context",
  "-m",
  "--max-count",
  "-M",
  "--max-columns",
  "-j",
  "--threads",
  "--sort",
  "--sortr",
  "--max-depth",
  "-d",
  "--type-add",
  "-r",
  "--replace",
  "--pre",
  "-E",
  "--encoding",
  "--colors",
  "--color",
];
const GREP_VALUES = [
  "-e",
  "--regexp",
  "-f",
  "--file",
  "-A",
  "-B",
  "-C",
  "-m",
  "--max-count",
  "--include",
  "--exclude",
  "--exclude-dir",
  "-d",
  "-D",
  "--label",
  "--color",
  "--colour",
];

function searched(args: string[], values: string[]): Act | undefined {
  const parsed = parse(args, values);
  // Patterns from a file: no word is the pattern. Two or more -e: one would hide the rest.
  if (parsed.has("--file")) return undefined;
  let patternCount = 0;
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i]!;
    if (SHORT_FILE_FLAG_RE.test(arg)) return undefined;
    if (arg === "-e" || arg === "--regexp" || arg.startsWith("--regexp=")) {
      patternCount += 1;
      if (patternCount > 1) return undefined;
    }
  }
  return search(parsed.value("-e", "--regexp") ?? parsed.positional[0]);
}

/// Files a reader named: head/tail take a count with -n and -c.
const SHORT_FILE_FLAG_RE = /^-[A-Za-z]*f/;
const PUSH_DANGEROUS_FLAG_RE = /^(?:-f|-d|--force.*|--delete)$/;

function readFiles(args: string[], values: string[] = []): Act | undefined {
  const pos = parse(args, values).positional;
  let filtered: string[] | undefined;
  for (let i = 0; i < pos.length; i += 1) {
    const file = pos[i]!;
    if (file === "-") {
      if (!filtered) filtered = pos.slice(0, i);
    } else if (filtered) {
      filtered.push(file);
    }
  }
  return read(filtered ?? pos);
}

function packageManager(tool: string): Rule {
  return (args) => {
    const [sub, ...rest] = args;
    switch (sub) {
      case undefined:
      case "install":
      case "i":
      case "add":
      case "ci":
        return { key: "command.installed", values: { tool } };
      case "test":
      case "t":
        return tested(tool, rest);
      case "build":
        return { key: "command.built", values: { tool } };
      case "run": {
        const [script, ...more] = rest;
        if (script === "build") return { key: "command.built", values: { tool } };
        if (script === "test") return tested(tool, more);
        return script && tool === "bun" && /\.[cm]?[jt]sx?$/.test(script) ? ranScript(script) : undefined;
      }
      default:
        return tool === "bun" && sub && /\.[cm]?[jt]sx?$/.test(sub) ? ranScript(sub) : undefined;
    }
  };
}

function tested(tool: string, args: string[]): Act {
  const file = parse(args, ["-t", "--test-name-pattern", "--timeout", "-p", "--package"]).positional.find((arg) =>
    /\.\w+$/.test(arg),
  );
  return file
    ? { key: "command.testedFile", values: { file: baseName(file) } }
    : { key: "command.tested", values: { tool } };
}

const SCRIPT = /\.(?:py|mjs|cjs|js|ts|tsx|rb|pl|sh|bash|zsh|swift)$/;

/// An interpreter running a script file names the script; `-c`, `-e`, `-` and modules say nothing,
/// except `-m pytest`.
function interpreter(args: string[]): Act | undefined {
  if (args[0] === "-m") return args[1] === "pytest" ? { key: "command.tested", values: { tool: "pytest" } } : undefined;
  const script = args.find((arg) => !arg.startsWith("-"));
  if (!script || args.slice(0, args.indexOf(script)).some((arg) => ["-c", "-e", "--eval", "-"].includes(arg)))
    return undefined;
  return SCRIPT.test(script) || script.includes("/") ? ranScript(script) : undefined;
}

/// The flags that send a body or a file, curl's and wget's.
const SENDS = [
  "-d",
  "--data",
  "--data-raw",
  "--data-binary",
  "--data-urlencode",
  "--data-ascii",
  "--json",
  "-F",
  "--form",
  "--form-string",
  "-T",
  "--upload-file",
  "--post-data",
  "--post-file",
  "--body-data",
  "--body-file",
];

/// curl's short options cluster with a value attached to the last (`-sXPOST`, `-dname=x`): the first
/// value-taking letter ends the cluster, so `-fsSL` takes none.
const CURL_VALUE_LETTERS = /[HdXoOuAeFwmbcT]/;
function shortValue(arg: string): { letter: string; value: string } | undefined {
  if (!/^-[A-Za-z]/.test(arg)) return undefined;
  const at = arg.slice(1).search(CURL_VALUE_LETTERS);
  return at < 0 ? undefined : { letter: arg[at + 1]!, value: arg.slice(at + 2) };
}
const attachedSend = (arg: string) => {
  const found = shortValue(arg);
  return Boolean(found && "dFT".includes(found.letter) && (found.value || arg.length > 2));
};
function attachedMethod(args: string[]): string | undefined {
  for (let i = 0; i < args.length; i += 1) {
    const found = shortValue(args[i]!);
    if (found?.letter === "X") return found.value || args[i + 1];
  }
  return undefined;
}

function fetched(args: string[]): Act | undefined {
  const { positional, has, value } = parse(args, [
    "-H",
    "--header",
    "-d",
    "--data",
    "--data-raw",
    "--data-binary",
    "-X",
    "--request",
    "-o",
    "--output",
    "-O",
    "-u",
    "--user",
    "-A",
    "--user-agent",
    "-e",
    "--referer",
    "-F",
    "--form",
    "-w",
    "--write-out",
    "-m",
    "--max-time",
    "--connect-timeout",
    "-b",
    "--cookie",
    "-c",
    "--cookie-jar",
    "--retry",
    "-T",
    "--upload-file",
    ...SENDS.filter((flag) => flag.startsWith("--")),
    "--method",
  ]);
  if (has("--config", "-K", "--next") || args.some((arg) => CURL_CONFIG_ATTACHED_RE.test(arg))) return undefined;
  const method = value("-X", "--request", "--method") ?? attachedMethod(args);
  // A request that sends something did more than fetch: its line says what.
  if ((method && method.toUpperCase() !== "GET") || has(...SENDS) || args.some(attachedSend)) return undefined;
  const url = positional.find((arg) => FETCH_URL_RE.test(arg));
  if (!url) return undefined;
  let page = url.startsWith("https://") ? url.slice(8) : url.startsWith("http://") ? url.slice(7) : url;
  const q = page.indexOf("?");
  const h = page.indexOf("#");
  const cut = q >= 0 && h >= 0 ? Math.min(q, h) : q >= 0 ? q : h;
  if (cut >= 0) page = page.slice(0, cut);
  if (page.length > 0 && page.charCodeAt(page.length - 1) === 47) page = page.slice(0, -1);
  return { key: "command.fetched", values: { url: oneLine(page) } };
}

/** Own entry for `name`, never an inherited one: `__proto__` or `constructor` as a command word
 *  must fall back to the plain line, not hit Object.prototype. */
function own<T>(table: Record<string, T>, name: string | undefined): T | undefined {
  return name !== undefined && Object.hasOwn(table, name) ? table[name] : undefined;
}

const PROGRAMS: Record<string, Rule> = {
  git: (args) => {
    // `git -C dir`, `-c key=value`, `--no-pager` precede the subcommand.
    let i = 0;
    while (i < args.length && args[i]!.startsWith("-"))
      i += ["-C", "-c", "--git-dir", "--work-tree"].includes(args[i]!) ? 2 : 1;
    const rule = own(GIT, args[i]);
    return rule?.(args.slice(i + 1));
  },
  gh: (args) => {
    const [group, sub, ...rest] = args;
    if (group === "api") {
      // Only a read: another method, or a field (making it a POST), reads as its line.
      const api = parse(args.slice(1), ["-X", "--method"]);
      const method = api.value("-X", "--method");
      if ((method && method.toUpperCase() !== "GET") || api.has("-f", "-F", "--field", "--raw-field", "--input"))
        return undefined;
      const path = parse(args.slice(1), [
        ...GH_VALUES,
        "-X",
        "--method",
        "-f",
        "-F",
        "--field",
        "--raw-field",
        "-H",
        "--header",
        "--input",
        "--hostname",
      ]).positional[0];
      return path ? { key: "command.gh.api", values: { path: oneLine(path) } } : undefined;
    }
    const subs = own(GH, group);
    return subs && own(subs, sub)?.(rest);
  },
  // `rg --files [path]` lists files; it searches nothing.
  rg: (args) => {
    // `--pre CMD` runs CMD on every file: not a search.
    if (args.some((arg) => /^--pre(?:=|$)/.test(arg))) return undefined;
    if (!args.includes("--files")) return searched(args, RG_VALUES);
    return listed(parse(args, RG_VALUES).positional[0]);
  },
  grep: (args) => searched(args, GREP_VALUES),
  egrep: (args) => searched(args, GREP_VALUES),
  fgrep: (args) => searched(args, GREP_VALUES),
  ag: (args) => searched(args, ["-G", "--file-search-regex", "-A", "-B", "-C", "-m", "--ignore"]),
  ls: (args) => listed(parse(args, ["-I", "--ignore", "-w", "--width"]).positional[0]),
  eza: (args) => listed(parse(args).positional[0]),
  tree: (args) => listed(parse(args, ["-L", "-I", "-P"]).positional[0]),
  // A find that deletes, runs a command or writes a file did more than list.
  find: (args) =>
    args.some((arg) => /^-(?:delete|exec|execdir|ok|okdir|fprint|fprint0|fprintf|fls)$/.test(arg))
      ? undefined
      : listed(findRoot(args)),
  fd: (args) =>
    args.some((arg) => /^(?:-[xX]|--exec|--exec-batch)(?:=|$)/.test(arg))
      ? undefined
      : listed(
          parse(args, [
            "-e",
            "--extension",
            "-t",
            "--type",
            "-d",
            "--max-depth",
            "-E",
            "--exclude",
            "-x",
            "--exec",
            "-X",
            "--exec-batch",
            "-c",
            "--color",
          ]).positional[1],
        ),
  cat: (args) => readFiles(args),
  nl: (args) => readFiles(args, ["-b", "-w", "-s", "-v", "-i", "-n"]),
  bat: (args) =>
    readFiles(args, ["-r", "--line-range", "-l", "--language", "--style", "--theme", "-H", "--highlight-line"]),
  head: (args) => readFiles(args, ["-n", "-c", "--lines", "--bytes"]),
  tail: (args) =>
    args.some((arg) => /^-[A-Za-z]*[fF]/.test(arg) || arg === "--follow")
      ? undefined
      : readFiles(args, ["-n", "-c", "--lines", "--bytes"]),
  sed: (args) => {
    // Only `sed -n 'x,yp' file` reads; other sed rewrites.
    const { positional, has } = parse(args, ["-e", "-f"]);
    if (!has("-n") || has("-i", "--in-place") || args.some((arg) => arg.startsWith("-i"))) return undefined;
    // A script that can run a command or write a file (`1e CMD`, `s/a/b/e`, `w FILE`) is not a read.
    if (!sedPrintsOnly(args)) return undefined;
    return has("-e") ? read(positional) : read(positional.slice(1));
  },
  curl: fetched,
  wget: fetched,
  cargo: (args) => {
    const sub = args.find((arg) => !arg.startsWith("+"));
    if (sub === "build" || sub === "b") return { key: "command.built", values: { tool: "cargo" } };
    if (sub === "test" || sub === "t" || sub === "nextest") return { key: "command.tested", values: { tool: "cargo" } };
    if (sub === "install" || sub === "add" || sub === "fetch")
      return { key: "command.installed", values: { tool: "cargo" } };
    return undefined;
  },
  npm: packageManager("npm"),
  pnpm: packageManager("pnpm"),
  yarn: packageManager("yarn"),
  bun: packageManager("bun"),
  pytest: () => ({ key: "command.tested", values: { tool: "pytest" } }),
  vitest: () => ({ key: "command.tested", values: { tool: "vitest" } }),
  jest: () => ({ key: "command.tested", values: { tool: "jest" } }),
  python: interpreter,
  python3: interpreter,
  node: interpreter,
  deno: (args) => (args[0] === "run" ? interpreter(args.slice(1)) : undefined),
  ruby: interpreter,
  bash: interpreter,
  sh: interpreter,
  zsh: interpreter,
  tsx: interpreter,
  mkdir: (args) => {
    const paths = parse(args, ["-m", "--mode"]).positional;
    return paths.length ? { key: "command.madeDir", values: { path: paths.join(", ") } } : undefined;
  },
  rm: (args) => {
    const paths = parse(args).positional;
    return paths.length ? { key: "command.removed", values: { path: paths.join(", ") } } : undefined;
  },
  mv: (args) => fromTo("command.moved", args),
  cp: (args) => fromTo("command.copied", args),
  // Our own tools, where the verb is plain.
  "agent-memory": (args) => {
    if (args[0] !== "search") return undefined;
    const query = parse(args.slice(1), ["--limit"]).positional.join(" ");
    return query
      ? { key: "command.searchedMemory", values: { query: subject(query) }, bare: "command.bare.memory" }
      : undefined;
  },
  "cmux-ci": (args) => {
    if (args[0] === "compile-check") return { key: "command.ci.compileCheck" };
    const at = args.indexOf("--");
    if (args[0] === "test" && at > 0 && at < args.length - 1)
      return { key: "command.ci.test", values: { command: oneLine(args.slice(at + 1).join(" ")) } };
    return undefined;
  },
  "lane-gh": (args): Act | undefined => {
    const sub = args[0];
    const third = args[2];
    if (sub === "push" && third) {
      for (let i = 0; i < args.length; i += 1) {
        if (PUSH_DANGEROUS_FLAG_RE.test(args[i]!)) return undefined;
      }
      return { key: "command.git.pushBranch", values: { branch: third } };
    }
    if (sub === "search" && (third || args.length > 3)) {
      let query = "";
      for (let i = 2; i < args.length; i += 1) {
        const part = args[i];
        if (part) query = query ? `${query} ${part}` : part;
      }
      return { key: "command.searchedGithub", values: { query: subject(query) } };
    }
    return undefined;
  },
  "glaeda-gh": (args) => {
    const [sub, kind, what] = args;
    return sub === "wait" && (kind === "run" || kind === "pr") && what
      ? { key: "command.waited", values: { target: oneLine(what) } }
      : undefined;
  },
  wt: (args) => {
    const { positional } = parse(args.slice(1), [
      "--from",
      "--at",
      "--name",
      "--include",
      "--topic",
      "--files",
      "--prior-art-ack",
    ]);
    return args[0] === "new" && positional[1]
      ? { key: "command.wt.new", values: { branch: positional[1] } }
      : undefined;
  },
};

function fromTo(key: StringKey, args: string[]): Act | undefined {
  const paths = parse(args, ["-t", "--target-directory", "-S", "--suffix"]).positional;
  return paths.length === 2 ? { key, values: { from: baseName(paths[0]!), to: baseName(paths[1]!) } } : undefined;
}

/// Commands read so far, newest last. An action depends on its text alone, and a live line asks for
/// the same running command every render, a full shell parse each time (2-3 ms a render of a
/// streaming chat with one long command; chat_switch stream bench). Bounded, oldest out.
const ACTIONS_KEPT = 256;
const actionsRead = new Map<string, CommandAction | undefined>();
let actionsReadChars = 0;

/// What a command did, from the table; undefined if unlisted. The result is shared: read, never
/// change it.
export function commandAction(command: string): CommandAction | undefined {
  const cacheable = command.length <= COMMAND_CACHE_MAX_CHARS;
  if (cacheable && actionsRead.has(command)) {
    const kept = actionsRead.get(command);
    actionsRead.delete(command);
    actionsRead.set(command, kept);
    return kept;
  }
  const action = readCommandAction(command);
  if (cacheable) {
    actionsRead.set(command, action);
    actionsReadChars += command.length;
    while (actionsRead.size > ACTIONS_KEPT || (actionsRead.size > 1 && actionsReadChars > ACTIONS_MAX_CHARS)) {
      const oldest = actionsRead.keys().next().value;
      if (oldest === undefined) break;
      actionsRead.delete(oldest);
      actionsReadChars = Math.max(0, actionsReadChars - oldest.length);
    }
  }
  return action;
}

/// The cache size, for its test.
export const commandActionsKept = () => actionsRead.size;

function readCommandAction(command: string): CommandAction | undefined {
  const parsed = parsedCommand(command);
  const { more, loops, values } = parsed;
  // The first stage names the step only if nothing else changes anything: no file write, no code run
  // inside a word, and later stages only trim (`curl … | bash` ran what it fetched, `cat a | tee b`
  // wrote b: both read as their line).
  if (stepRunsInside(parsed)) return undefined;
  const parts = parsedStages(parsed);
  const first = parts[0];
  if (parts.length === 1 && first) {
    const wrote = heredocWrite(first);
    if (wrote) return { ...wrote, ...(more ? { more } : {}) };
  }
  if (!first || first.writes) return undefined;
  for (let i = 1; i < parts.length; i += 1) {
    if (!passesThrough(parts[i]!)) return undefined;
  }
  const words = unwrap(first.words.map((word) => word.text));
  const program = words[0];
  if (!program) return undefined;
  const rule = own(PROGRAMS, baseName(program));
  if (!rule) return undefined;
  const args = words.slice(1);
  // Each argument as typed: `'$x'` in single quotes is no variable.
  // Fast path: when no raw argument contains `$`, `expandWord` cannot find any variable reference.
  const argStart = first.words.length - args.length;
  let hasDollar = false;
  for (let i = argStart; i < first.words.length; i += 1) {
    if (first.words[i]!.raw.includes("$")) {
      hasDollar = true;
      break;
    }
  }
  const act = hasDollar
    ? expanded(
        rule,
        args,
        first.words.slice(argStart).map((word) => word.raw),
        loops,
        values,
      )
    : rule(args);
  const loop = act !== undefined && loops.some((each) => each.name !== undefined);
  return act && { ...act, ...(more ? { more } : {}), ...(loop ? { loop } : {}) };
}

/// `$name` and `${name}` in label text: a name the step could not read, as `expandWord` leaves it.
const VARIABLE = /\$\{?([A-Za-z_]\w*)\}?/g;
const BRACE_VAR_RE = /^[#!]?([A-Za-z_]\w*)/;
const PLAIN_VAR_RE = /^[A-Za-z_]\w*/;

/// A word as the shell reads it: unquoted, with each `$name`/`${name}` outside single quotes and
/// not after a backslash filled in by `value` (left as `$name` if none). A `${…}` beyond a name
/// (`${F:-x}`, `${#F}`, `${F%.md}`) goes in `odd` and stays whole as `$F`, never cut to `${F`.
function expandWord(
  raw: string,
  value: (name: string) => string | undefined = () => undefined,
): { text: string; names: string[]; odd: string[] } {
  let text = "";
  const names: string[] = [];
  const odd: string[] = [];
  let quoted = false;
  for (let i = 0; i < raw.length; i += 1) {
    const c = raw[i]!;
    if (c === "\\" && i + 1 < raw.length) {
      const next = raw[i + 1]!;
      // In double quotes a backslash escapes only `$`, a backtick, `"`, `\` and a newline.
      if (!quoted || '$`"\\\n'.includes(next)) {
        text += next;
        i += 1;
        continue;
      }
    } else if (c === "'" && !quoted) {
      const end = raw.indexOf("'", i + 1);
      const stop = end < 0 ? raw.length : end;
      text += raw.slice(i + 1, stop);
      i = stop;
      continue;
    } else if (c === '"') {
      quoted = !quoted;
      continue;
    } else if (c === "$" && raw[i + 1] === "{") {
      const close = raw.indexOf("}", i + 2);
      const inside = raw.slice(i + 2, close < 0 ? raw.length : close);
      const name = BRACE_VAR_RE.exec(inside)?.[1];
      if (name) {
        const plain = inside === name;
        (plain ? names : odd).push(name);
        text += (plain ? value(name) : undefined) ?? `$${name}`;
        i = close < 0 ? raw.length : close;
        continue;
      }
    } else if (c === "$") {
      const name = PLAIN_VAR_RE.exec(raw.slice(i + 1))?.[0];
      if (name) {
        names.push(name);
        text += value(name) ?? `$${name}`;
        i += name.length;
        continue;
      }
    }
    text += c;
  }
  return { text, names, odd };
}

/// A read including a file it cannot name reads as its count: "Read 1 file", "Read 3 files".
const countedRead = (files: string[]): Act =>
  files.length === 1
    ? { key: "tools.read.one", files }
    : { key: "tools.read.other", values: { n: files.length }, files };

const isCountedRead = (act: Act) => act.key === "tools.read.one" || act.key === "tools.read.other";

/// What a rule names once its variables read as values: a loop's (`for f in a.md b.md; do git show
/// main:$f; done`: "Read 2 files (a.md, b.md)") or an earlier typed assignment (`F=a/b.json; cat
/// "$F"`). An unreadable variable (from `$(…)`, a glob loop, the environment, `${F:-x}`) leaves the
/// row unnamed, so a label never shows `$f` (Leo, 2026-11-21, on "Read $f": "this is not a good
/// enough tool call heading that we have derived"); `commandSaid` names it instead.
function sameStringValues(a: StringValues | undefined, b: StringValues | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  let countA = 0;
  for (const key in a) {
    if (!Object.hasOwn(a, key)) continue;
    const va = a[key];
    if (va === undefined) continue;
    countA += 1;
    if (!Object.hasOwn(b, key)) return false;
    const vb = b[key];
    if (va === vb) continue;
    if (typeof va === "number" && typeof vb === "number" && !Number.isFinite(va) && !Number.isFinite(vb)) continue;
    return false;
  }
  let countB = 0;
  for (const key in b) {
    if (!Object.hasOwn(b, key)) continue;
    if (b[key] !== undefined) countB += 1;
  }
  return countA === countB;
}

function expanded(
  rule: Rule,
  args: string[],
  raws: readonly string[],
  loops: readonly Loop[],
  values: ReadonlyMap<string, string>,
): Act | undefined {
  const names = new Set<string>();
  let odd: Set<string> | undefined;
  const hasVarAt: boolean[] = [];
  for (let i = 0; i < raws.length; i += 1) {
    const raw = raws[i]!;
    if (!raw.includes("$")) {
      hasVarAt.push(false);
      continue;
    }
    const each = expandWord(raw);
    const hasVars = each.names.length > 0 || each.odd.length > 0;
    hasVarAt.push(hasVars);
    for (let j = 0; j < each.names.length; j += 1) names.add(each.names[j]!);
    if (each.odd.length > 0) {
      odd ??= new Set();
      for (let j = 0; j < each.odd.length; j += 1) {
        const name = each.odd[j]!;
        names.add(name);
        odd.add(name);
      }
    }
  }
  if (names.size === 0) return rule(args);
  const fixed = new Map<string, string>();
  // A name this step cannot read (`H=$(…)`, a glob loop's) is fine where the label never shows it
  // (`--match-head-commit $H`), not where it does ("Read $f").
  const unread = new Set<string>();
  let loop: { name: string; values: string[] } | undefined;
  for (const name of names) {
    if (odd?.has(name)) {
      unread.add(name);
      continue;
    }
    // The innermost loop of that name is the one its step reads.
    let bound: Loop | undefined;
    for (let i = loops.length - 1; i >= 0; i -= 1) {
      if (loops[i]!.name === name) {
        bound = loops[i];
        break;
      }
    }
    if (bound) {
      if (!bound.values?.length) unread.add(name);
      else if (loop) return undefined;
      else loop = { name, values: bound.values };
      continue;
    }
    const value = values.get(name);
    if (value !== undefined) fixed.set(name, value);
    else unread.add(name);
  }
  const fill = (pass?: string) => {
    const out: string[] = [];
    const resolve = (name: string) => (name === loop?.name ? pass : fixed.get(name));
    for (let at = 0; at < args.length; at += 1) {
      out.push(hasVarAt[at] ? expandWord(raws[at]!, resolve).text : args[at]!);
    }
    return out;
  };
  const hidesValues = (actValues: StringValues | undefined): boolean => {
    if (!actValues) return false;
    for (const key in actValues) {
      if (!Object.hasOwn(actValues, key)) continue;
      const val = actValues[key];
      if (typeof val !== "string" || !val.includes("$")) continue;
      VARIABLE.lastIndex = 0;
      let match: RegExpExecArray | null;
      while ((match = VARIABLE.exec(val)) !== null) {
        if (unread.has(match[1]!)) return true;
      }
    }
    return false;
  };
  const hasUnreadLoopName = (): boolean => {
    for (const name of unread) {
      for (let i = 0; i < loops.length; i += 1) {
        if (loops[i]!.name === name) return true;
      }
    }
    return false;
  };
  const shown = (act: Act | undefined): Act | undefined => {
    // Only the label matters: `cat "$H/README.md"` still reads "Read README.md".
    if (!act || !unread.size || !hidesValues(act.values)) return act;
    // Reads through an earlier-set name (`cat "$OUT"`) still count ("Read 1 file"). An unreadable loop name (`for f in *.md`) leaves the count unknown, so the row is unnamed.
    const reads = act.key === "command.read" || act.key === "command.readFiles";
    if (!reads || !act.files?.length || hasUnreadLoopName()) return undefined;
    return countedRead(act.files);
  };
  if (!loop) return shown(rule(fill()));
  const all: Act[] = [];
  let allHaveFiles = true;
  let anyCounted = false;
  for (let i = 0; i < loop.values.length; i += 1) {
    const act = shown(rule(fill(loop.values[i])));
    if (act === undefined) return undefined;
    all.push(act);
    if (!act.files?.length) allHaveFiles = false;
    else if (isCountedRead(act)) anyCounted = true;
  }
  if (allHaveFiles) {
    const seen = new Set<string>();
    const files: string[] = [];
    for (let i = 0; i < all.length; i += 1) {
      const actFiles = all[i]!.files!;
      for (let j = 0; j < actFiles.length; j += 1) {
        const file = actFiles[j]!;
        if (seen.has(file)) continue;
        seen.add(file);
        files.push(file);
      }
    }
    // A pass reading an unnamable file (`cat "$f" "$OUT"`) keeps the whole loop a count ("Read 3 files (a.md, $OUT, b.md)").
    return anyCounted ? countedRead(files) : read(files);
  }
  // Identical passes (`for i in 1 2 3; do git status; done`) read once.
  const firstAct = all[0]!;
  for (let i = 1; i < all.length; i += 1) {
    const act = all[i]!;
    if (act.key !== firstAct.key || !sameStringValues(act.values, firstAct.values)) return undefined;
  }
  return firstAct;
}

/// An action in the reader's language: "Searched memory for “x”".
export function actionText(t: Translate, action: CommandAction): string {
  return t(action.key, action.values ?? {});
}

/// The file of a standalone shell read; a pipeline can do more with the contents.
export function singleFileRead(command: string): string | undefined {
  if (command.includes("|")) return undefined;
  const action = commandAction(command);
  if (action?.key === "command.read" && !action.more && action.files?.length === 1) return action.files[0];
  return undefined;
}

// Rows and groups.

export function commandLook(): CommandLabelLook {
  return experimentArm(commandLabelLook);
}

// A background shell has its own lifecycle after the foreground launch returns.
const running = (tool: Tool) =>
  tool.background ? tool.background.state === "running" : tool.status === "pending" || tool.status === "in_progress";

const succeeded = (tool: Tool) =>
  (tool.background ? tool.background.state === "completed" : tool.status === "completed") &&
  tool.status !== "failed" &&
  tool.status !== "stopped" &&
  (tool.exitCode === undefined || tool.exitCode === 0) &&
  (tool.background?.exitCode === undefined || tool.background.exitCode === 0);

/// Tray rules name the first interesting program; a transcript title covers the full command, so later work, writes and substitutions must not hide behind it.
export function commandSummary(
  t: Translate,
  command: string,
  configured: readonly CommandRule[],
  completed: boolean | "background" = false,
  depth = 0,
): string | undefined {
  const match = ruleOf(command, configured);
  if (!match) return undefined;
  const parsed = parsedCommand(command);
  const { step, before, more, loops } = parsed.working;
  if (more || loops.length) return undefined;
  for (let i = 0; i < before.length; i += 1) {
    if (!isSetup(before[i]!)) return undefined;
  }
  if (step === parsed.step ? stepRunsInside(parsed) : RUNS_INSIDE.test(step)) return undefined;
  const parts = workingStagesOf(parsed);
  const first = parts[0];
  if (!first || first.writes) return undefined;
  for (let i = 1; i < parts.length; i += 1) {
    if (!passesThrough(parts[i]!)) return undefined;
  }

  const { read } = match;
  if ("text" in read) return read.text;
  // Use the broad HTTP, push and PR merge titles only when the action parser agrees: a DELETE, force-push or auto merge means something else.
  if (read.key === "commandRules.fetchingFrom" && commandAction(step)?.key !== "command.fetched") return undefined;
  if (read.key === "commandRules.pushing" || read.key === "commandRules.pushingBranch") {
    const key = commandAction(step)?.key;
    if (key !== "command.git.push" && key !== "command.git.pushBranch") return undefined;
  }
  if (read.key === "commandRules.merging" && commandAction(step)?.key !== "command.gh.prMerge") return undefined;
  let values = read.values;
  if (read.inner !== undefined) {
    if (depth >= 3) return undefined;
    const label = commandSummary(t, read.inner, configured, false, depth + 1);
    if (!label) return undefined;
    values = { ...values, label };
  }
  if (completed && read.key === "commandRules.waiting") return t("command.waitedDuration", values);
  if (completed && read.key === "commandRules.testingAll") {
    const program = unwrap(first.words.map((word) => word.text))[0];
    if (program) return t("command.tested", { tool: baseName(program) });
  }
  const label = t(read.key, values);
  // Background rows show their terminal state beside the label.
  return completed === true ? `${label} · ${t("bgTask.state.completed")}` : label;
}

/// Cache of finished command labels, per language and rules: scrolling or re-rendering a long
/// transcript asks for the same finished rows repeatedly. Bounded, oldest out.
const FINISHED_SAID_KEPT = 512;
let finishedSaidFor: { t: Translate; rules: readonly CommandRule[]; said: Map<string, string | undefined> } | undefined;

/// Prefer the author's description, even while running or failed. Past-tense actions describe successful exits only; ShellBlock keeps the raw command.
export function commandSaid(t: Translate, tool: Tool): string | undefined {
  const description = tool.description?.trim();
  if (description) return description;
  const command = tool.command?.trim();
  if (!command) return undefined;
  const rawRules = currentCommandRules();
  const rules = rawRules.length === 0 ? EMPTY_RULES : rawRules;
  if (running(tool)) return runningCommandSaid(t, command, rules);
  const success = succeeded(tool);
  const completed: boolean | "background" = success && (tool.background ? "background" : true);
  const stateTag = !success ? "0" : completed === "background" ? "2" : "1";
  const cacheKey = `${stateTag}\u0000${command}`;
  if (finishedSaidFor?.t !== t || finishedSaidFor.rules !== rules) {
    finishedSaidFor = { t, rules, said: new Map() };
  }
  const kept = finishedSaidFor.said;
  if (kept.has(cacheKey)) {
    const said = kept.get(cacheKey);
    kept.delete(cacheKey);
    kept.set(cacheKey, said);
    return said;
  }
  const action = success ? commandAction(command) : undefined;
  const said =
    action && !action.more
      ? actionText(t, action)
      : (pipelineSaid(t, command) ?? scriptSaid(t, command) ?? commandSummary(t, command, rules, completed));
  kept.set(cacheKey, said);
  if (kept.size > FINISHED_SAID_KEPT) kept.delete(kept.keys().next().value as string);
  return said;
}

/// Cache of a running command's line, per language and rules: the live line asked on every streaming render, each a shell parse and rule match (~2.5 ms; chat_switch stream bench). A new translator or rules reset it. Bounded, oldest out.
const RUNNING_SAID_KEPT = 256;
let runningSaidFor: { t: Translate; rules: readonly CommandRule[]; said: Map<string, string | undefined> } | undefined;

function runningCommandSaid(t: Translate, command: string, rules: readonly CommandRule[]): string | undefined {
  if (runningSaidFor?.t !== t || runningSaidFor.rules !== rules) runningSaidFor = { t, rules, said: new Map() };
  const kept = runningSaidFor.said;
  if (kept.has(command)) {
    const said = kept.get(command);
    kept.delete(command);
    kept.set(command, said);
    return said;
  }
  const file = singleFileRead(command);
  const said = file
    ? t("command.read", { file: baseName(file) })
    : (scriptSaid(t, command, true) ?? commandSummary(t, command, rules));
  kept.set(command, said);
  if (kept.size > RUNNING_SAID_KEPT) kept.delete(kept.keys().next().value as string);
  return said;
}

/// The running lines kept, for its test.
export const runningSaidKept = () => runningSaidFor?.said.size ?? 0;

/// A pipeline into inline code reads as its programs and files, "Ran ffmpeg → python3 on *.mov" (Leo, 2026-11-07: "surely you can make it, like, stretch across the line a little bit more"); CSS ellipsis cuts the overflow.
function pipelineSaid(t: Translate, command: string): string | undefined {
  const summary = pipelineSummary(command);
  if (!summary) return undefined;
  const text = summary.files.length
    ? t("command.ranOn", { command: summary.programs, target: summary.files.join(", ") })
    : t("tools.ranCommand", { command: summary.programs });
  return summary.more ? undefined : text;
}

/// The "Ran <line>" a row draws when nothing names it: finished calls drop trailing plumbing; the `command` look, running calls and the live line keep it as written (setup removed, one-space whitespace) (#36940).
/// Kept per look and finish: a row scrolled into view asks again for a line it drew before, and each
/// ask is a full shell parse (170 ms of a 7M-event chat's scroll went here). Bounded, oldest out.
export function commandLine(command: string, look: CommandLabelLook = commandLook(), finished = true): string {
  const cacheable = command.length <= COMMAND_CACHE_MAX_CHARS;
  const key = cacheable ? `${finished && look !== "command" ? "clean" : "short"}\u0000${command}` : "";
  if (cacheable) {
    const kept = linesDrawn.get(key);
    if (kept !== undefined) {
      linesDrawn.delete(key);
      linesDrawn.set(key, kept);
      return kept;
    }
  }
  const line = drawnCommandLine(command, look, finished);
  if (cacheable) {
    linesDrawn.set(key, line);
    linesDrawnChars += key.length + line.length;
    while (linesDrawn.size > LINES_KEPT || (linesDrawn.size > 1 && linesDrawnChars > LINES_MAX_CHARS)) {
      const oldest = linesDrawn.entries().next().value;
      if (oldest === undefined) break;
      linesDrawn.delete(oldest[0]);
      linesDrawnChars = Math.max(0, linesDrawnChars - (oldest[0].length + oldest[1].length));
    }
  }
  return line;
}

const LINES_KEPT = 1024;
const linesDrawn = new Map<string, string>();
let linesDrawnChars = 0;

registerHiddenCacheTrimmer(() => {
  const dropped = parsedCommands.size + actionsRead.size + linesDrawn.size;
  if (dropped === 0) return 0;
  parsedCommands.clear();
  parsedCommandsChars = 0;
  actionsRead.clear();
  actionsReadChars = 0;
  linesDrawn.clear();
  linesDrawnChars = 0;
  return dropped;
});

/// The cache size, for its test.
export const commandLinesKept = () => linesDrawn.size;

function drawnCommandLine(command: string, look: CommandLabelLook, finished: boolean): string {
  if (finished && look !== "command") return cleanCommand(command);
  return mainStep(command).more ? wholeLine(command) : shortCommand(command, ROW_WIDTH);
}

/// A finished group doing one kind of thing: "Searched memory twice", "Read 3 files". Undefined for a mixed group, which keeps "Ran N commands": a combined sentence needs a phrase per verb per language, and the rows already say each.
export function commandGroupSaid(
  t: Translate,
  tools: readonly Tool[],
  look: CommandLabelLook = commandLook(),
): string | undefined {
  if (look === "command" || look === "cleaned" || tools.length < 2 || !tools.every(succeeded)) return undefined;
  const actions: CommandAction[] = [];
  for (const tool of tools) {
    const action = tool.command ? commandAction(tool.command) : undefined;
    if (!action || action.more) return undefined;
    actions.push(action);
  }
  let allHaveFiles = true;
  for (let i = 0; i < actions.length; i += 1) {
    if (!actions[i]!.files?.length) {
      allHaveFiles = false;
      break;
    }
  }
  if (allHaveFiles) {
    const files = new Set<string>();
    for (let i = 0; i < actions.length; i += 1) {
      const list = actions[i]!.files!;
      for (let j = 0; j < list.length; j += 1) files.add(list[j]!);
    }
    const n = files.size;
    return n === 1 ? t("tools.read.one") : t("tools.read.other", { n });
  }
  const firstLabel = actionText(t, actions[0]!);
  let sameLabel = true;
  for (let i = 1; i < actions.length; i += 1) {
    if (actionText(t, actions[i]!) !== firstLabel) {
      sameLabel = false;
      break;
    }
  }
  let phrase: string | undefined;
  if (sameLabel) {
    phrase = firstLabel;
  } else {
    const firstBare = actions[0]!.bare;
    if (firstBare) {
      let sameBare = true;
      for (let i = 1; i < actions.length; i += 1) {
        if (actions[i]!.bare !== firstBare) {
          sameBare = false;
          break;
        }
      }
      if (sameBare) phrase = t(firstBare);
    }
  }
  if (!phrase) return undefined;
  return actions.length === 2
    ? t("commandGroup.twice", { action: phrase })
    : t("commandGroup.times", { action: phrase, n: actions.length });
}
