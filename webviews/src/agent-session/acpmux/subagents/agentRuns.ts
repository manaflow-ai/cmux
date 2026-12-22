// Command syntax for possible agent invocations (`codex exec …`, `claude -p …`, `acpmux run …`).
// This parser supplies no session identity: Bash stays a shell row even when it executes one.
// subagentFold.ts uses a parent-session command only to match an explicit child-session record.
// The command is read with a shell tokenizer (quotes,
// escapes, `;`/`&&`/`|`, `{ … }`, heredocs and `<` redirections), never by searching its text:
// a heredoc that mentions `codex exec`, a `grep "codex exec"` or a `codex exec --help` starts no
// agent. Wrappers that only run the next words (`timeout 600`, `nohup`, `env X=1`, `sr`, the
// `perl -e 'alarm N; exec @ARGV'` timeout) are looked through, and so are the command strings
// `reach HOST '…'`, `ssh HOST '…'` and `sh -c '…'` run, which name the machine it runs on.
//
// Each agent CLI's grammar is in ``CLIS``: what makes it start a non-interactive run (a
// subcommand or a flag), which options take a value, and where its model, effort, prompt and
// session name are. The family is the executable's own (`codex`, `claude`) or, for acpmux, the
// harness its `-m HARNESS[/MODEL]` names.

import { sliceWhole } from "../../../ui/wholeChars";

/// One agent a shell call starts.
export type AgentRun = {
  /// Its harness family (`codex`, `claude`), or the harness acpmux was told to run (`claude-sr2`);
  /// none for an acpmux run that names no harness (the daemon's default).
  harness?: string;
  model?: string;
  effort?: string;
  /// What it was asked, when the command carries it: an inline argument, or the heredoc or
  /// here-string its standard input reads.
  prompt?: string;
  /// The acpmux session's name (`-n`), which the session list finds it by.
  session?: string;
  /// The machine it runs on: `reach HOST`, `ssh HOST` or acpmux's `--host`.
  host?: string;
  /// The chat `acpmux run --parent` starts it under (acpmux #25019): a sub-session of that chat,
  /// whose state and reply its log records (subagentFold.ts `reduceChild`).
  parent?: string;
};

type Stdin = { text?: string; file?: string };
type Simple = { argv: string[]; stdin?: Stdin };

type Cli = {
  /// The family the executable runs; acpmux's comes from `-m`.
  family?: string;
  /// A subcommand that starts a run (`codex exec`), or a flag that does (`claude -p`).
  sub?: ReadonlySet<string>;
  flag?: ReadonlySet<string>;
  /// Options that take a value (`-m gpt-5`, `--model=gpt-5`).
  values: ReadonlySet<string>;
  model?: readonly string[];
  effort?: readonly string[];
  /// Codex's `-c key=value`: `model` and `model_reasoning_effort` set the same.
  config?: readonly string[];
  /// acpmux's `-m HARNESS[/MODEL]`.
  harnessModel?: readonly string[];
  name?: readonly string[];
  host?: readonly string[];
  /// A run that reads its prompt from a file starts all the same, with no prompt to show.
  promptFile?: readonly string[];
  /// The prompt is the first positional word (`first`), or every one (`all`, acpmux's words).
  prompt: "first" | "all";
  /// A run with neither a prompt nor a prompt file reads its standard input.
  stdinPrompt: boolean;
  hasParent: boolean;
};

/// Words written as one string, split at spaces.
const spaced = (list: string) => list.split(" ");
const spacedSet = (list: string): ReadonlySet<string> => new Set(list.split(" "));

const CLIS: Record<string, Cli> = {
  codex: {
    family: "codex",
    sub: spacedSet("exec e"),
    values: spacedSet(
      "-c --config -m --model -p --profile -C --cd -s --sandbox -a --ask-for-approval -i --image -o --output-last-message --output-schema --color --add-dir --enable --disable --local-provider",
    ),
    model: spaced("-m --model"),
    config: spaced("-c --config"),
    prompt: "first",
    stdinPrompt: true,
    hasParent: false,
  },
  claude: {
    family: "claude",
    flag: spacedSet("-p --print"),
    values: spacedSet(
      "--model --fallback-model --effort --output-format --input-format --allowedTools --allowed-tools --disallowedTools --disallowed-tools --permission-mode --append-system-prompt --system-prompt --mcp-config --settings --setting-sources --add-dir --session-id --resume -r --max-turns --agents --agent --debug-file",
    ),
    model: spaced("--model"),
    effort: spaced("--effort"),
    prompt: "first",
    stdinPrompt: true,
    hasParent: false,
  },
  acpmux: {
    sub: spacedSet("run new exec"),
    values: spacedSet(
      "-p --preset --host -n --name --cwd --policy --mode -m --model -e --effort --timeout --on-permission --retries --stall --prompt-id --worktree --prompt-file --report-to --group --from --parent",
    ),
    harnessModel: spaced("-m --model"),
    effort: spaced("-e --effort"),
    name: spaced("-n --name"),
    host: spaced("--host"),
    promptFile: spaced("--prompt-file"),
    prompt: "all",
    stdinPrompt: false,
    hasParent: true,
  },
};

const PARENT_OPTION = ["--parent"] as const;
const EMPTY_FLAGS: ReadonlySet<string> = new Set();
const TIME_VALUES = spacedSet("-o -f --output --format");
const EXEC_VALUES = spacedSet("-a");
const NICE_VALUES = spacedSet("-n");
const CAFFEINATE_VALUES = spacedSet("-t -w");
const TIMEOUT_VALUES = spacedSet("-s --signal -k --kill-after");
const SHELL_VALUES = spacedSet("-o +o -O +O --rcfile --init-file");
const SSH_VALUES = spacedSet("-i -p -o -l -F -J -L -R -D -W -b -c -E -m -O -S -w");

const ASSIGNMENT = /^[A-Za-z_][A-Za-z0-9_]*=/;
const COMMAND_QUERY_OPT = /^-[a-zA-Z]*[vV]/;
const PERL_BUNDLE = /^-[wnpaTtWXsUSc]*[eE](.*)$/s;
const PERL_TIMEOUT = /^\s*(?:alarm\s+\d+\s*;\s*)?exec\s*\(?\s*@ARGV\s*\)?\s*;?\s*$/;
const SHELL_OPT = /^[-+]./;
const SHELL_C_OPT = /^-[a-zA-Z]*c[a-zA-Z]*$/;
const ARRAY_ASSIGN = /^[A-Za-z_]\w*\+?=$/;
const DIGITS_ONLY = /^\d+$/;
const UNQUOTE_RE = /^(["'])(.*)\1$/s;
const PROMPT_PREFIX_RE = /^\s*(?:#+|[-*>]|\d+\.)\s+/;
const CWD_RESET_RE = /\n?Shell cwd was reset to [^\n]*\s*$/;
const BG_OUTPUT_RE = /Output is being written to: (\S+?)\.?(?:\s|$)/;
const LEADING_TABS_RE = /^\t+/;

/// The agent `command` starts, or undefined when it starts none. The first one wins when it
/// starts several.
export function agentRun(command: string): AgentRun | undefined {
  return runIn(command, undefined, undefined, 0);
}

/// The agent a command given as its words (Codex's `["bash", "-lc", "…"]`) starts, or undefined.
export function agentRunOf(argv: readonly string[]): AgentRun | undefined {
  return unwrap(withoutAssignments(argv), undefined, undefined, 0, 0);
}

/// Fast-reject commands that cannot possibly invoke any known agent CLI: without quotes or
/// backslashes, `lex` never splits or stitches tokens across escapes, so a CLI name can only
/// appear if it is a literal substring of `command`.
function mayMentionAgentCli(command: string): boolean {
  return (
    command.includes("codex") ||
    command.includes("claude") ||
    command.includes("acpmux") ||
    command.includes("'") ||
    command.includes('"') ||
    command.includes("\\")
  );
}

/// `stdin` is what the command string's own standard input reads (`reach H '…' < prompt.txt`):
/// its commands that redirect none read it.
function runIn(
  command: string,
  stdin: Stdin | undefined,
  host: string | undefined,
  depth: number,
): AgentRun | undefined {
  // A command string inside a command string inside …: deep enough for `reach H 'sh -c "…"'`.
  if (depth > 4 || !mayMentionAgentCli(command)) return undefined;
  const simples = simpleCommands(command);
  for (let i = 0; i < simples.length; i += 1) {
    const simple = simples[i]!;
    const found = unwrap(withoutAssignments(simple.argv), simple.stdin ?? stdin, host, depth, 0);
    if (found) return found;
  }
  return undefined;
}

const base = (word: string) => {
  const slash = word.lastIndexOf("/");
  return slash < 0 ? word : word.slice(slash + 1);
};

/// The words after a simple command's leading `NAME=value` assignments (`X=1 codex …`).
function withoutAssignments(words: readonly string[]): readonly string[] {
  let at = 0;
  while (at < words.length && ASSIGNMENT.test(words[at]!)) at += 1;
  return at === 0 ? words : words.slice(at);
}

/// Wrappers looked through in one command (`nohup timeout 60 env codex …`) at most.
const MAX_WRAPPERS = 8;

/// Looks through the wrappers before the command that runs, then reads that command. `hops`
/// counts the wrappers looked through so far.
function unwrap(
  words: readonly string[],
  stdin: Stdin | undefined,
  host: string | undefined,
  depth: number,
  hops: number,
): AgentRun | undefined {
  if (words.length === 0 || hops > MAX_WRAPPERS) return undefined;
  const name = base(words[0]!);
  switch (name) {
    case "command": {
      const rest = words.slice(1);
      // `command -v codex` (or `-p -v`) only asks where it is.
      const after = skipFlags(rest, EMPTY_FLAGS);
      const optEnd = rest.length - after.length;
      for (let i = 0; i < optEnd; i += 1) {
        if (COMMAND_QUERY_OPT.test(rest[i]!)) return undefined;
      }
      return unwrap(after, stdin, host, depth, hops + 1);
    }
    case "nohup":
    case "sr":
      return unwrap(skipFlags(words.slice(1), EMPTY_FLAGS), stdin, host, depth, hops + 1);
    case "time":
      return unwrap(skipFlags(words.slice(1), TIME_VALUES), stdin, host, depth, hops + 1);
    case "exec":
      return unwrap(skipFlags(words.slice(1), EXEC_VALUES), stdin, host, depth, hops + 1);
    case "nice":
      return unwrap(skipFlags(words.slice(1), NICE_VALUES), stdin, host, depth, hops + 1);
    case "caffeinate":
      return unwrap(skipFlags(words.slice(1), CAFFEINATE_VALUES), stdin, host, depth, hops + 1);
    case "env":
      return env(words.slice(1), (next) => unwrap(next, stdin, host, depth, hops + 1));
    case "timeout":
    case "gtimeout": {
      // Its options, then its duration, then the command.
      const after = skipFlags(words.slice(1), TIMEOUT_VALUES);
      return unwrap(after.slice(1), stdin, host, depth, hops + 1);
    }
    case "perl": {
      const rest = words.slice(1);
      // `perl -e 'alarm 600; exec @ARGV' [--] codex exec …`: the script, among its leading options,
      // runs the words after them. A word before it is a program file, which runs instead.
      let at = 0;
      let script: string | undefined;
      while (at < rest.length && rest[at]!.startsWith("-")) {
        const word = rest[at]!;
        at += 1;
        if (word === "--") break;
        // `-e SCRIPT`, `-eSCRIPT`, and after switches that take no value (`-we SCRIPT`).
        const bundle = PERL_BUNDLE.exec(word);
        if (bundle) script = bundle[1] ? bundle[1] : rest[at++];
      }
      // Only a script that is the timeout itself: an alarm, then exec of the words after it.
      if (script === undefined || !PERL_TIMEOUT.test(script)) return undefined;
      return unwrap(rest.slice(at), stdin, host, depth, hops + 1);
    }
    case "sh":
    case "bash":
    case "zsh":
    case "dash": {
      const rest = words.slice(1);
      // Its leading options, `-c` among them (`-lc`): the script is the first word after them. A
      // word before `-c` is a script file, which runs instead.
      let at = 0;
      let command = false;
      while (at < rest.length && SHELL_OPT.test(rest[at]!) && rest[at] !== "--") {
        const word = rest[at]!;
        if (SHELL_C_OPT.test(word)) command = true;
        at += SHELL_VALUES.has(word) ? 2 : 1;
      }
      if (rest[at] === "--") at += 1;
      const script = command ? rest[at] : undefined;
      return script === undefined ? undefined : runIn(script, stdin, host, depth + 1);
    }
    case "reach": {
      const target = words[1];
      return target && words.length > 2 ? runIn(words.slice(2).join(" "), stdin, target, depth + 1) : undefined;
    }
    case "ssh": {
      const after = skipFlags(words.slice(1), SSH_VALUES);
      const target = after[0];
      if (!target || after.length <= 1) return undefined;
      const atSign = target.lastIndexOf("@");
      const targetHost = atSign < 0 ? target : target.slice(atSign + 1);
      return runIn(after.slice(1).join(" "), stdin, targetHost, depth + 1);
    }
  }
  const cli = CLIS[name];
  return cli ? read(cli, words.slice(1), stdin, host) : undefined;
}

/// `env [options] [NAME=value …] command …`: its options (`-u NAME`, `-C DIR`), and `-S STRING`
/// (`--split-string=STRING`, `-SSTRING`), whose string it splits into words that go before the
/// rest, then its assignments, then the command.
function env(args: readonly string[], run: (words: readonly string[]) => AgentRun | undefined): AgentRun | undefined {
  let at = 0;
  let split: string[] = [];
  while (at < args.length && args[at]!.startsWith("-") && args[at] !== "-") {
    const word = args[at]!;
    at += 1;
    if (word === "--") break;
    if (word === "-u" || word === "-C" || word === "--unset" || word === "--chdir") {
      at += 1;
      continue;
    }
    let text: string | undefined | null = null;
    if (word === "-S" || word === "--split-string") text = args[at++];
    else if (word.startsWith("--split-string=")) text = word.slice("--split-string=".length);
    else if (word.startsWith("-S")) text = word.slice(2);
    if (text === null) continue;
    // A string that is not one simple command: env runs what it splits it to, which this does not read.
    const words = text === undefined ? undefined : splitWords(text);
    if (!words) return undefined;
    split = words;
  }
  return run(withoutAssignments(split.length > 0 ? [...split, ...args.slice(at)] : args.slice(at)));
}

/// A string's words as a shell reads one simple command's; undefined when it holds more than one.
function splitWords(text: string): string[] | undefined {
  const commands = simpleCommands(text);
  return commands.length === 1 ? commands[0]!.argv : commands.length === 0 ? [] : undefined;
}

/// The words after the leading options; `values` are the options that take the next word.
function skipFlags(words: readonly string[], values: ReadonlySet<string>): string[] {
  let at = 0;
  while (at < words.length && words[at]!.startsWith("-") && words[at] !== "-") {
    const word = words[at]!;
    at += 1;
    if (word === "--") break;
    if (values.has(word)) at += 1;
  }
  return words.slice(at);
}

/// An option's value: `-m x`, `--model=x`, or `-mx` for a short one.
function optionValue(word: string, next: string | undefined, names: readonly string[]): string | undefined | null {
  for (let i = 0; i < names.length; i += 1) {
    const option = names[i]!;
    if (word === option) return next ?? null;
    if (option.startsWith("--") && word.startsWith(`${option}=`)) return word.slice(option.length + 1);
    if (option.length === 2 && !word.startsWith("--") && word.startsWith(option) && word.length > 2) {
      return word.charCodeAt(2) === 61 /* = */ ? word.slice(3) : word.slice(2);
    }
  }
  return undefined;
}

function read(cli: Cli, args: readonly string[], stdin: Stdin | undefined, host: string | undefined) {
  // Before a `--`, which ends the options: `codex exec -- --help` asks Codex about its help.
  const end = args.indexOf("--");
  const optLimit = end < 0 ? args.length : end;
  for (let i = 0; i < optLimit; i += 1) {
    const word = args[i]!;
    if (word === "--help" || word === "-h" || word === "--version" || word === "-V") return undefined;
  }
  const run: AgentRun = { ...(cli.family && { harness: cli.family }), ...(host && { host }) };
  // The subcommand that started the run, or the flag.
  let started: string | undefined;
  let file = false;
  const words: string[] = [];
  for (let at = 0; at < args.length; at += 1) {
    const word = args[at]!;
    const next = args[at + 1];
    if (word === "--") {
      for (let j = at + 1; j < args.length; j += 1) words.push(args[j]!);
      break;
    }
    if (word.startsWith("-") && word !== "-") {
      if (cli.flag?.has(word)) started = word;
      if (cli.model) {
        const model = optionValue(word, next, cli.model);
        if (typeof model === "string") run.model = model;
      }
      if (cli.effort) {
        const effort = optionValue(word, next, cli.effort);
        if (typeof effort === "string") run.effort = effort;
      }
      if (cli.name) {
        const name = optionValue(word, next, cli.name);
        if (typeof name === "string") run.session = name;
      }
      if (cli.host) {
        const remote = optionValue(word, next, cli.host);
        if (typeof remote === "string") run.host = remote;
      }
      if (cli.promptFile && optionValue(word, next, cli.promptFile) !== undefined) file = true;
      if (cli.harnessModel) {
        const both = optionValue(word, next, cli.harnessModel);
        if (typeof both === "string") {
          const slash = both.indexOf("/");
          run.harness = slash < 0 ? both : both.slice(0, slash);
          if (slash >= 0 && slash + 1 < both.length) run.model = both.slice(slash + 1);
        }
      }
      if (cli.config) {
        const config = optionValue(word, next, cli.config);
        if (typeof config === "string") {
          const eq = config.indexOf("=");
          if (eq >= 0) {
            const key = config.slice(0, eq).trim();
            if (key === "model" || key === "model_reasoning_effort") {
              const setting = unquote(config.slice(eq + 1).trim());
              if (setting) {
                if (key === "model") run.model = setting;
                else run.effort = setting;
              }
            }
          }
        }
      }
      if (cli.values.has(word)) at += 1;
      continue;
    }
    if (cli.sub && started === undefined) {
      // The first positional word is the subcommand: another one (`acpmux send`) starts no agent.
      if (!cli.sub.has(word)) return undefined;
      started = word;
      continue;
    }
    words.push(word);
  }
  if (started === undefined) return undefined;
  const prompt = cli.prompt === "first" ? words[0] : words.length > 0 ? words.join(" ") : undefined;
  if (prompt !== undefined && prompt !== "-") run.prompt = prompt;
  else if ((prompt === "-" || (!file && cli.stdinPrompt)) && stdin?.text !== undefined) run.prompt = stdin.text;
  // A session `acpmux new` makes with nothing to do runs no agent yet.
  if (started === "new" && prompt === undefined && !file) return undefined;
  // `acpmux run --parent` (acpmux #25019) makes a sub-session of that chat, with typed state and result.
  if (cli.hasParent) {
    for (let at = 0; at < optLimit; at += 1) {
      const parent = optionValue(args[at]!, at + 1 < optLimit ? args[at + 1] : undefined, PARENT_OPTION);
      if (typeof parent === "string") run.parent = parent;
    }
  }
  return run;
}

const unquote = (value: string) => value.replace(UNQUOTE_RE, "$2");

// ---- the tokenizer

/// A word keeps its source (`raw`): a quoted `}` closes nothing.
type Token = { word: string; raw: string } | { op: string; heredoc?: number };

/// The simple commands of a shell command line, each with what its standard input reads when a
/// redirection says (`< file`, a heredoc, a here-string). Pipelines, lists and groups split into
/// their commands; a `$(…)` or a backquote stays one word, unread.
export function simpleCommands(src: string): Simple[] {
  const { tokens, bodies } = lex(src);
  const out: Simple[] = [];
  let current: Simple = { argv: [] };
  const end = () => {
    if (current.argv.length > 0) out.push(current);
    current = { argv: [] };
  };
  for (let at = 0; at < tokens.length; at += 1) {
    const token = tokens[at]!;
    if ("word" in token) {
      // `args=(codex exec "x")` assigns an array: its words are data.
      const open = tokens[at + 1];
      if (ARRAY_ASSIGN.test(token.raw) && open && "op" in open && open.op === "(") {
        at = bodyEnd(tokens, at + 1);
        continue;
      }
      // `function f { … }` defines one too.
      if (current.argv.length === 0 && token.word === "function" && tokens[at + 1] && "word" in tokens[at + 1]!) {
        const paren = tokens[at + 2];
        const close = tokens[at + 3];
        const parens = paren && "op" in paren && paren.op === "(" && close && "op" in close && close.op === ")";
        at = bodyEnd(tokens, at + (parens ? 4 : 2));
        continue;
      }
      // Reserved words that open or close a compound command start no command of their own.
      if (current.argv.length === 0 && RESERVED.has(token.word)) continue;
      current.argv.push(token.word);
      continue;
    }
    const op = token.op;
    // `f() { … }` defines a function: its body runs only when it is called, which this does not follow.
    const next = tokens[at + 1];
    if (op === "(" && current.argv.length === 1 && next && "op" in next && next.op === ")") {
      current = { argv: [] };
      at = bodyEnd(tokens, at + 2);
      continue;
    }
    if (op === "<" || op === "<<<" || op.startsWith("<<")) {
      if (op === "<" || op === "<<<") {
        const target = tokens[at + 1];
        if (target && "word" in target) {
          current.stdin = op === "<" ? { file: target.word } : { text: target.word };
          at += 1;
        }
      } else {
        // The delimiter word, then the body read at the next line.
        if (tokens[at + 1] && "word" in tokens[at + 1]!) at += 1;
        current.stdin = { text: bodies[token.heredoc ?? -1] ?? "" };
      }
      continue;
    }
    if (REDIRECT.has(op)) {
      if (tokens[at + 1] && "word" in tokens[at + 1]!) at += 1;
      continue;
    }
    end();
  }
  end();
  return out;
}

/// The last token of the compound command that starts at or after `from` (past newlines): a
/// `{ … }` group or a `( … )` subshell, each to its matching close.
function bodyEnd(tokens: readonly Token[], from: number): number {
  let at = from;
  while (at < tokens.length && "op" in tokens[at]! && (tokens[at] as { op: string }).op === ";") at += 1;
  const first = tokens[at];
  if (!first) return tokens.length;
  const group = "word" in first && first.raw === "{";
  if (!group && !("op" in first && first.op === "(")) return at - 1;
  let depth = 0;
  for (; at < tokens.length; at += 1) {
    const token = tokens[at]!;
    const opens = group ? "word" in token && token.raw === "{" : "op" in token && token.op === "(";
    const closes = group ? "word" in token && token.raw === "}" : "op" in token && token.op === ")";
    if (opens) depth += 1;
    else if (closes && --depth === 0) return at;
  }
  return tokens.length;
}

const RESERVED = spacedSet("{ } ! if then else elif fi do done while until esac");
const REDIRECT = spacedSet(">> >| >& <& <> &> &>> >");

/// Match one of the 21 shell operators at `src[at]`, longest-first (`&>>` before `&>` before `&`).
function matchOperator(src: string, at: number, code: number): string | undefined {
  switch (code) {
    case 38: {
      // &
      const c1 = src.charCodeAt(at + 1);
      if (c1 === 62 /* > */) return src.charCodeAt(at + 2) === 62 ? "&>>" : "&>";
      if (c1 === 38 /* & */) return "&&";
      return "&";
    }
    case 60: {
      // <
      const c1 = src.charCodeAt(at + 1);
      if (c1 === 60 /* < */) {
        const c2 = src.charCodeAt(at + 2);
        if (c2 === 60 /* < */) return "<<<";
        if (c2 === 45 /* - */) return "<<-";
        return "<<";
      }
      if (c1 === 38 /* & */) return "<&";
      if (c1 === 62 /* > */) return "<>";
      return "<";
    }
    case 62: {
      // >
      const c1 = src.charCodeAt(at + 1);
      if (c1 === 62 /* > */) return ">>";
      if (c1 === 124 /* | */) return ">|";
      if (c1 === 38 /* & */) return ">&";
      return ">";
    }
    case 124: {
      // |
      const c1 = src.charCodeAt(at + 1);
      if (c1 === 124 /* | */) return "||";
      if (c1 === 38 /* & */) return "|&";
      return "|";
    }
    case 59: // ;
      return src.charCodeAt(at + 1) === 59 ? ";;" : ";";
    case 40: // (
      return "(";
    case 41: // )
      return ")";
    default:
      return undefined;
  }
}

function lex(src: string): { tokens: Token[]; bodies: string[] } {
  const tokens: Token[] = [];
  const bodies: string[] = [];
  // Heredocs whose body starts at the next line: their index in `bodies`, delimiter and `<<-`.
  let pending: { index: number; delimiter: string; strip: boolean }[] = [];
  let at = 0;
  const n = src.length;
  while (at < n) {
    const code = src.charCodeAt(at);
    if (code === 10 /* \n */) {
      tokens.push({ op: ";" });
      at += 1;
      if (pending.length > 0) {
        for (let p = 0; p < pending.length; p += 1) {
          const doc = pending[p]!;
          const lines: string[] = [];
          while (at < n) {
            const stop = src.indexOf("\n", at);
            const rawLine = src.slice(at, stop < 0 ? n : stop);
            at = stop < 0 ? n : stop + 1;
            const line = doc.strip ? rawLine.replace(LEADING_TABS_RE, "") : rawLine;
            if (line === doc.delimiter) break;
            lines.push(line);
          }
          bodies[doc.index] = lines.join("\n");
        }
        pending = [];
      }
      continue;
    }
    if (code === 32 || code === 9 || code === 13) {
      at += 1;
      continue;
    }
    if (code === 92 /* \ */ && src.charCodeAt(at + 1) === 10 /* \n */) {
      at += 2;
      continue;
    }
    if (code === 35 /* # */) {
      const nl = src.indexOf("\n", at + 1);
      at = nl < 0 ? n : nl;
      continue;
    }
    const op = matchOperator(src, at, code);
    if (op) {
      at += op.length;
      if (op === "<<" || op === "<<-") {
        while (at < n && (src.charCodeAt(at) === 32 || src.charCodeAt(at) === 9)) at += 1;
        const [word, after] = readWord(src, at);
        at = after;
        const index = bodies.length;
        bodies.push("");
        pending.push({ index, delimiter: word, strip: op === "<<-" });
        tokens.push({ op, heredoc: index }, { word, raw: word });
      } else tokens.push({ op });
      continue;
    }
    const [word, after, raw] = readWord(src, at);
    at = after;
    // A file descriptor before a redirection (`2>&1`) is part of it.
    if (at < n && (src.charCodeAt(at) === 62 || src.charCodeAt(at) === 60) && DIGITS_ONLY.test(word)) continue;
    tokens.push({ word, raw });
  }
  return { tokens, bodies };
}

function isWordBreak(code: number): boolean {
  return (
    code === 32 ||
    code === 9 ||
    code === 10 ||
    code === 13 ||
    code === 59 ||
    code === 38 ||
    code === 124 ||
    code === 40 ||
    code === 41 ||
    code === 60 ||
    code === 62
  );
}

/// One word from `start`: quotes removed, escapes read, a `$(…)` or a backquote kept as written.
function readWord(src: string, start: number): [string, number, string] {
  let at = start;
  let word = "";
  let hasBuilt = false;
  const n = src.length;
  while (at < n) {
    const code = src.charCodeAt(at);
    if (isWordBreak(code)) break;
    if (code === 92 /* \ */) {
      if (!hasBuilt) {
        word = src.slice(start, at);
        hasBuilt = true;
      }
      if (src.charCodeAt(at + 1) === 10 /* \n */) at += 2;
      else {
        if (at + 1 < n) word += src[at + 1]!;
        at += 2;
      }
      continue;
    }
    if (code === 39 /* ' */) {
      if (!hasBuilt) {
        word = src.slice(start, at);
        hasBuilt = true;
      }
      const close = src.indexOf("'", at + 1);
      const stop = close < 0 ? n : close;
      word += src.slice(at + 1, stop);
      at = stop + 1;
      continue;
    }
    if (code === 36 /* $ */ && src.charCodeAt(at + 1) === 39 /* ' */) {
      if (!hasBuilt) {
        word = src.slice(start, at);
        hasBuilt = true;
      }
      at += 2;
      while (at < n && src.charCodeAt(at) !== 39) {
        if (src.charCodeAt(at) === 92 && at + 1 < n) {
          const e = src[at + 1]!;
          word += e === "n" ? "\n" : e === "t" ? "\t" : e;
          at += 2;
        } else word += src[at++]!;
      }
      at += 1;
      continue;
    }
    if (code === 34 /* " */) {
      if (!hasBuilt) {
        word = src.slice(start, at);
        hasBuilt = true;
      }
      at += 1;
      let seg = at;
      while (at < n && src.charCodeAt(at) !== 34) {
        const dc = src.charCodeAt(at);
        if (dc === 92 /* \ */) {
          const nc = src.charCodeAt(at + 1);
          if (at + 1 >= n || nc === 36 || nc === 96 || nc === 34 || nc === 92 || nc === 10) {
            if (at > seg) word += src.slice(seg, at);
            if (nc !== 10) word += src[at + 1];
            at += 2;
            seg = at;
            continue;
          }
        } else if (dc === 36 /* $ */ && src.charCodeAt(at + 1) === 40 /* ( */) {
          if (at > seg) word += src.slice(seg, at);
          const close = closing(src, at + 1);
          word += src.slice(at, close);
          at = close;
          seg = at;
          continue;
        }
        at += 1;
      }
      if (at > seg) word += src.slice(seg, at);
      at += 1;
      continue;
    }
    if (code === 36 /* $ */ && (src.charCodeAt(at + 1) === 40 /* ( */ || src.charCodeAt(at + 1) === 123) /* { */) {
      if (!hasBuilt) {
        word = src.slice(start, at);
        hasBuilt = true;
      }
      const close = closing(src, at + 1);
      word += src.slice(at, close);
      at = close;
      continue;
    }
    if (code === 96 /* ` */) {
      if (!hasBuilt) {
        word = src.slice(start, at);
        hasBuilt = true;
      }
      const close = src.indexOf("`", at + 1);
      const stop = close < 0 ? n : close + 1;
      word += src.slice(at, stop);
      at = stop;
      continue;
    }
    const segStart = at;
    at += 1;
    while (at < n) {
      const pc = src.charCodeAt(at);
      if (isWordBreak(pc) || pc === 92 || pc === 39 || pc === 34 || pc === 36 || pc === 96) break;
      at += 1;
    }
    if (hasBuilt) word += src.slice(segStart, at);
  }
  if (!hasBuilt) {
    const plain = src.slice(start, at);
    return [plain, at, plain];
  }
  return [word, at, src.slice(start, at)];
}

/// The index after the bracket that closes the one at `open`, past quotes inside.
function closing(src: string, open: number): number {
  const openCode = src.charCodeAt(open);
  const pairCode = openCode === 40 /* ( */ ? 41 /* ) */ : 125; /* } */
  let depth = 0;
  let at = open;
  const n = src.length;
  while (at < n) {
    const c = src.charCodeAt(at);
    if (c === 92 /* \ */) at += 2;
    else if (c === 39 /* ' */) {
      const close = src.indexOf("'", at + 1);
      at = close < 0 ? n : close + 1;
    } else if (c === 34 /* " */) {
      at += 1;
      while (at < n && src.charCodeAt(at) !== 34) at += src.charCodeAt(at) === 92 ? 2 : 1;
      at += 1;
    } else {
      if (c === openCode) depth += 1;
      else if (c === pairCode) {
        depth -= 1;
        if (depth === 0) return at + 1;
      }
      at += 1;
    }
  }
  return n;
}

// ---- what the card shows

/// The first line of `prompt` that says something, without Markdown's heading or list marks.
export function promptTitle(prompt: string | undefined): string | undefined {
  if (!prompt) return undefined;
  let start = 0;
  const n = prompt.length;
  while (start <= n) {
    const nl = prompt.indexOf("\n", start);
    const end = nl < 0 ? n : nl;
    if (end > start) {
      const line = prompt.slice(start, end).replace(PROMPT_PREFIX_RE, "").trim();
      if (line) return line.length > 120 ? `${sliceWhole(line, 119)}…` : line;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return undefined;
}

/// "gpt-6-astra xhigh": the model and effort a run names, for its card's model.
export function runModel(run: Pick<AgentRun, "model" | "effort">): string | undefined {
  if (run.model && run.effort) return `${run.model} ${run.effort}`;
  return run.model || run.effort || undefined;
}

/// The family of a harness or profile id (`claude-sr2` is Claude's).
export function harnessFamily(harness: string): string {
  for (let i = 0; i < harness.length; i += 1) {
    const c = harness.charCodeAt(i);
    if (c === 45 /* - */ || c === 95 /* _ */ || c === 47 /* / */) {
      return harness.slice(0, i).toLowerCase();
    }
  }
  return harness.toLowerCase();
}

/// A harness's family as a name: "Codex", "Claude".
export function harnessLabel(harness: string): string {
  const family = harnessFamily(harness);
  return family.charAt(0).toUpperCase() + family.slice(1);
}

const TOKENS_USED_MARKER = "tokens used\n";

/// Find the end offset of the last `/^tokens used\n[\d,]+\n/gm` match in `text`, or -1 if none.
function lastTokensUsedEnd(text: string): number {
  let searchFrom = text.length;
  while (searchFrom >= 0) {
    const pos = text.lastIndexOf(TOKENS_USED_MARKER, searchFrom);
    if (pos < 0) return -1;
    // `/m` `^` matches at offset 0 or right after a JS LineTerminator (\n, \r, \u2028, \u2029).
    const prev = pos === 0 ? -1 : text.charCodeAt(pos - 1);
    if (prev === -1 || prev === 10 || prev === 13 || prev === 0x2028 || prev === 0x2029) {
      let j = pos + TOKENS_USED_MARKER.length;
      const digitsStart = j;
      while (j < text.length) {
        const c = text.charCodeAt(j);
        if ((c >= 48 && c <= 57) || c === 44) j += 1;
        else break;
      }
      if (j > digitsStart && j < text.length && text.charCodeAt(j) === 10 /* \n */) {
        return j + 1;
      }
    }
    searchFrom = pos - 1;
  }
  return -1;
}

/// What a run's agent finally said, from the call's output: the shell's own trailer (Claude
/// Code's "Shell cwd was reset") off, and with Codex's log in it (`codex exec … 2>&1`), only what
/// follows its last "tokens used" count, which is the final message. Undefined for no text.
export function runReply(output: string | undefined): string | undefined {
  if (!output) return undefined;
  let text = output.includes("Shell cwd was reset to ") ? output.replace(CWD_RESET_RE, "") : output;
  const afterTokens = lastTokensUsedEnd(text);
  if (afterTokens >= 0) text = text.slice(afterTokens);
  text = text.trim();
  if (!text) return undefined;
  // The end is what it said last; a long log keeps its last part.
  return text.length > 6000 ? `…${text.slice(-6000)}` : text;
}

/// Where Claude Code writes a background shell's output ("Output is being written to: /…/x.output."),
/// which a later read of that file shows.
export function backgroundOutputPath(output: string | undefined): string | undefined {
  if (!output || !output.includes("Output is being written to: ")) return undefined;
  return BG_OUTPUT_RE.exec(output)?.[1];
}
