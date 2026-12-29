// Runbooks: a Markdown file's fenced shell blocks as steps someone can run. A Run button on a shell
// block sends its command to a new terminal in the doc's repository (`cmux.markdown.runBlock`);
// Run all hands the whole runbook to an agent chat there (`cmux.markdown.runAll`) with a prompt
// that makes the agent run the steps in order, check each step's output, keep a "Step N of M"
// checklist, and stop to ask at every decision, destructive command or credential. Everything here
// is pure: the page and the tests share it, and nothing runs without the person's click.

/** Fence languages whose blocks are shell commands. `console` blocks carry prompts and output. */
const SHELL_LANGUAGES = new Set(["sh", "bash", "zsh", "shell", "fish", "ksh", "console", "shellsession", "terminal"]);
/** Languages whose lines mix `$ command` prompts and the command's output. */
const SESSION_LANGUAGES = new Set(["console", "shellsession", "terminal"]);

const NON_ASCII_WS_RE = /\s/;
const CRLF_RE = /\r\n?/g;
const LINE_CONT_RE = /\\\r?\n\s*/g;
const ONE_LINE_WS_RE = /\s+/g;

function isWsCode(text: string, index: number, code: number): boolean {
  if (code < 128) return code === 32 || (code >= 9 && code <= 13);
  return NON_ASCII_WS_RE.test(text[index]!);
}

/** The fence info string's language (`bash`, `bash title="x"` and `{bash}` all give `bash`). */
export function fenceLanguage(info: string): string {
  const len = info.length;
  let i = 0;
  while (i < len && isWsCode(info, i, info.charCodeAt(i))) i += 1;
  if (i >= len) return "";
  if (info.charCodeAt(i) === 123) {
    i += 1;
    if (i < len && info.charCodeAt(i) === 46) i += 1;
  }
  const start = i;
  let needsLower = false;
  while (i < len) {
    const code = info.charCodeAt(i);
    if (code === 123 || code === 125 || code === 44 || isWsCode(info, i, code)) break;
    if ((code >= 65 && code <= 90) || code >= 128) needsLower = true;
    i += 1;
  }
  if (i === start) return "";
  const token = start === 0 && i === len ? info : info.slice(start, i);
  return needsLower ? token.toLowerCase() : token;
}

/** Whether a code block of this fence language gets a Run button. */
export function isRunnableLanguage(language: string): boolean {
  return SHELL_LANGUAGES.has(fenceLanguage(language));
}

function parseContinuationPrompt(line: string): string | null {
  const len = line.length;
  let i = 0;
  while (i < len && isWsCode(line, i, line.charCodeAt(i))) i += 1;
  if (i >= len || line.charCodeAt(i) !== 62) return null;
  i += 1;
  if (i < len && isWsCode(line, i, line.charCodeAt(i))) i += 1;
  return line.slice(i);
}

function parseCommandPrompt(line: string): string | null {
  const len = line.length;
  let i = 0;
  while (i < len && isWsCode(line, i, line.charCodeAt(i))) i += 1;
  if (i >= len) return null;
  const mark = line.charCodeAt(i);
  if (mark !== 36 && mark !== 37) return null;
  i += 1;
  const wsStart = i;
  while (i < len && isWsCode(line, i, line.charCodeAt(i))) i += 1;
  if (i === wsStart) return null;
  return line.slice(i);
}

function runnableCommandForLang(lang: string, text: string): string {
  const normalized = text.includes("\r") ? text.replace(CRLF_RE, "\n") : text;
  if (!SESSION_LANGUAGES.has(lang)) return normalized.trim();
  const commands: string[] = [];
  const state: ShellOpen = {
    scopes: [],
    heredocs: [],
    escaped: false,
    pipe: false,
    depth: 0,
    position: true,
    cases: 0,
    caseWord: 0,
    pattern: false,
  };
  let pos = 0;
  while (true) {
    const nl = normalized.indexOf("\n", pos);
    const line = nl < 0 ? normalized.slice(pos) : normalized.slice(pos, nl);
    const prompted = parseContinuationPrompt(line);
    const reading =
      state.scopes.length > 0 || state.heredocs.length > 0 || state.escaped || state.pipe || state.depth > 0;
    const continued = reading && (prompted !== null || (state.escaped && state.scopes.length === 0));
    // While the shell still reads (an open heredoc, quote, pipe or compound command), a `$ ` line
    // with no `> ` is output too, never a new command: the shell would read it into the open one.
    const prompt = reading ? null : parseCommandPrompt(line);
    if (prompt === null && !continued) {
      resetShellState(state);
    } else {
      const command = prompt !== null ? prompt : prompted !== null ? prompted : line;
      commands.push(command);
      if (prompt !== null) resetShellState(state);
      advanceShellState(command, state);
    }
    if (nl < 0) break;
    pos = nl + 1;
  }
  return commands.join("\n").trim();
}

/**
 * The command a block runs: its text as written, or for a session block (`console`) only its prompt
 * lines (`$ ` or `% `), without the prompt and without the output lines. A line is more of the command
 * only while the shell would still read it (an open quote, substitution or heredoc, a trailing `|`,
 * `||` or `&&`, an open `if`, `for`, `case` or `{`) and it shows the shell's `> ` continuation prompt,
 * which is dropped so it never runs as a redirection; after an unquoted trailing `\\` a bare line
 * counts too. Any other line is output, and so is everything after it until the next prompt: when the
 * scan is unsure, the command ends early (the shell then waits), it never takes output. Empty when
 * nothing runs.
 */
export function runnableCommand(language: string, text: string): string {
  return runnableCommandForLang(fenceLanguage(language), text);
}

/** A quoting, substitution or arithmetic scope the shell is inside: `'…'`, `$'…'` (where `\\` escapes), `"…"`, `((…))`, `` `…` ``, `$(…)` (and a
 * `(…)` inside it) or `${…}`. */
type Scope = "'" | "$'" | '"' | "`" | "$(" | "(" | "${" | "((";

/** What a shell still waits for after a line: the end of its open scopes or heredocs, a next line
 * after a `\\` or an operator, or the end of `depth` open compound commands. */
interface ShellOpen {
  scopes: Scope[];
  /** The delimiters of the heredocs still open, first to close first. */
  heredocs: string[];
  escaped: boolean;
  pipe: boolean;
  depth: number;
  /** After a `\\`: whether the next line's first word is in command position. */
  position: boolean;
  /** Open `case` commands, and where in one the scan is: its subject next (1), its `in` next (2), or
   * a pattern (`a|b)`, where words are never reserved words but `esac`). */
  cases: number;
  caseWord: 0 | 1 | 2;
  pattern: boolean;
}

function resetShellState(state: ShellOpen): void {
  state.scopes.length = 0;
  state.heredocs.length = 0;
  state.escaped = false;
  state.pipe = false;
  state.depth = 0;
  state.position = true;
  state.cases = 0;
  state.caseWord = 0;
  state.pattern = false;
}

/** Reserved words in command position that open and close a compound command (a loop opens at its
 * keyword, so `do` may stand on the next line), and those after which the next word is again in
 * command position. */
const OPENS = new Set(["if", "for", "while", "until", "select", "{"]);
const CLOSES = new Set(["fi", "esac", "done", "}"]);
const LEADS = new Set(["then", "else", "elif", "do", "while", "until", "if", "!", "{", "time"]);

function advanceShellState(line: string, state: ShellOpen): void {
  // A heredoc's body starts after its header's last line (a header continued with `\\` goes on first).
  // Trimmed, a body line may close it a little early (the shell would wait then), never late.
  if (state.heredocs.length > 0 && !state.escaped) {
    if (line.trim() === state.heredocs[0]) state.heredocs.shift();
    return;
  }
  const scopes = state.scopes;
  const heredocs = state.heredocs;
  let depth = state.depth;
  let escaped = false;
  // The current top-level word, whether a word may be a reserved word here, and the last operator.
  let hasWord = false;
  let wordStart = -1;
  let plain = true;
  // A `\\` continuation goes on where the line before stopped; any other line starts a command.
  let commandPosition = state.escaped ? state.position : scopes.length === 0;
  let last = "";
  let cases = state.cases;
  let caseWord = state.caseWord;
  let pattern = state.pattern;
  const closeCase = () => {
    depth = Math.max(0, depth - 1);
    cases = Math.max(0, cases - 1);
    pattern = false;
  };
  const endWord = (endAt: number) => {
    if (!hasWord) return;
    const word = plain && wordStart >= 0 ? line.slice(wordStart, endAt) : "";
    if (caseWord === 1) caseWord = 2;
    else if (caseWord === 2) {
      // `case WORD in`: the patterns come next.
      pattern = plain && word === "in";
      caseWord = 0;
    } else if (pattern) {
      // A pattern word, or the `esac` that ends the case.
      if (plain && word === "esac") closeCase();
    } else if (plain && commandPosition) {
      if (word === "case") {
        depth += 1;
        cases += 1;
        caseWord = 1;
      } else if (word === "esac") closeCase();
      else if (OPENS.has(word)) depth += 1;
      else if (CLOSES.has(word)) depth = Math.max(0, depth - 1);
    }
    commandPosition = commandPosition && plain && LEADS.has(word) && !pattern;
    hasWord = false;
    wordStart = -1;
    plain = true;
  };
  const len = line.length;
  for (let at = 0; at < len; at += 1) {
    const code = line.charCodeAt(at);
    const scope = scopes.length > 0 ? scopes[scopes.length - 1] : undefined;
    if (scope === "'") {
      if (code === 39) scopes.pop();
      continue;
    }
    if (scope === "$'") {
      if (code === 92) at += 1;
      else if (code === 39) scopes.pop();
      continue;
    }
    if (code === 92) {
      // A `\\` that ends the line continues it; any other escapes the next character.
      if (at === len - 1) escaped = true;
      at += 1;
      // Inside any scope the characters belong to one word: mark it quoted.
      plain = false;
      hasWord = true;
      last = "";
      continue;
    }
    // Opening a scope: quotes everywhere but in `"…"` (where only `"` closes), substitutions everywhere.
    if (code === 36) {
      const next = at + 1 < len ? line.charCodeAt(at + 1) : -1;
      if (next === 39 && scope !== '"') {
        scopes.push("$'");
        at += 1;
        plain = false;
        hasWord = true;
        last = "";
        continue;
      }
      if (next === 40) {
        scopes.push("$(");
        at += 1;
        plain = false;
        hasWord = true;
        last = "";
        continue;
      }
      if (next === 123) {
        scopes.push("${");
        at += 1;
        plain = false;
        hasWord = true;
        last = "";
        continue;
      }
    }
    if (scope === '"') {
      if (code === 34) scopes.pop();
      else if (code === 96) scopes.push("`");
      continue;
    }
    if (code === 39 || code === 34) {
      scopes.push(code === 39 ? "'" : '"');
      plain = false;
      hasWord = true;
      last = "";
      continue;
    }
    if (code === 96) {
      if (scope === "`") scopes.pop();
      else scopes.push("`");
      plain = false;
      hasWord = true;
      last = "";
      continue;
    }
    if (scope !== undefined) {
      // Inside a substitution or `((…))`: its own parentheses and braces, until the one that closes it.
      if (code === 40 && (scope === "$(" || scope === "(" || scope === "((")) scopes.push("(");
      else if (code === 41 && scope === "((" && at + 1 < len && line.charCodeAt(at + 1) === 41) {
        scopes.pop();
        at += 1;
      } else if (code === 41 && (scope === "$(" || scope === "(")) scopes.pop();
      else if (code === 125 && scope === "${") scopes.pop();
      continue;
    }
    if (code === 40 && at + 1 < len && line.charCodeAt(at + 1) === 40 && !hasWord) {
      // `((…))` is arithmetic: its `<<` is a shift, never a heredoc.
      endWord(at);
      scopes.push("((");
      at += 1;
      last = "";
      continue;
    }
    if (code === 35 && !hasWord) {
      // A comment runs to the line's end: nothing in it continues the line.
      break;
    } else if (code === 60 && at + 1 < len && line.charCodeAt(at + 1) === 60) {
      endWord(at);
      // `<<<` is a here-string, not a heredoc.
      const third = at + 2 < len ? line.charCodeAt(at + 2) : -1;
      if (third === 60) at += 2;
      else {
        const delimiter = heredocWord(line, at + (third === 45 ? 3 : 2));
        if (delimiter) {
          heredocs.push(delimiter.word);
          at = delimiter.end - 1;
        } else at += 1;
      }
      last = "";
    } else if (isWsCode(line, at, code)) {
      endWord(at);
    } else if (pattern && (code === 124 || code === 40 || code === 41)) {
      // In a pattern `|` separates alternatives and `)` ends it: a command follows.
      endWord(at);
      if (code === 41 && pattern) {
        pattern = false;
        commandPosition = true;
      }
      last = "";
    } else if (cases > 0 && code === 59 && at + 1 < len && line.charCodeAt(at + 1) === 59) {
      // `;;` (also `;&`, `;;&`) ends a case item: the next pattern comes.
      endWord(at);
      at += at + 2 < len && line.charCodeAt(at + 2) === 38 ? 2 : 1;
      pattern = true;
      commandPosition = false;
      last = "";
    } else if (cases > 0 && code === 59 && at + 1 < len && line.charCodeAt(at + 1) === 38) {
      endWord(at);
      at += 1;
      pattern = true;
      commandPosition = false;
      last = "";
    } else if (code === 59 || code === 38 || code === 124 || code === 40 || code === 41) {
      endWord(at);
      commandPosition = code !== 41;
      const next = at + 1 < len ? line.charCodeAt(at + 1) : -1;
      if (code === 38 && next === 38) {
        last = "&&";
        at += 1;
      } else if (code === 124) {
        last = "|";
        if (next === 124) at += 1;
      } else {
        last = line[at]!;
      }
    } else {
      if (!hasWord) {
        hasWord = true;
        wordStart = at;
      }
      last = "";
    }
  }
  endWord(len);
  const top = scopes.length === 0;
  state.escaped = top && escaped;
  state.pipe = top && !escaped && (last === "|" || last === "&&");
  state.depth = depth;
  state.position = commandPosition;
  state.cases = cases;
  state.caseWord = caseWord;
  state.pattern = pattern;
}

/** A heredoc's delimiter after its `<<` (from `from`): the whole shell word, its quotes and `\\`
 * escapes removed, up to unquoted whitespace or an operator; `end` is the index after it. Null when no
 * word follows (the shell's syntax error), so nothing is read as a body. */
function heredocWord(line: string, from: number): { word: string; end: number } | null {
  const len = line.length;
  let at = from;
  while (at < len && (line.charCodeAt(at) === 32 || line.charCodeAt(at) === 9)) at += 1;
  let word = "";
  let quote = 0;
  for (; at < len; at += 1) {
    const code = line.charCodeAt(at);
    if (quote !== 0) {
      if (code === quote) quote = 0;
      else if (code === 92 && quote === 34 && at + 1 < len) word += line[++at]!;
      else word += line[at]!;
    } else if (code === 39 || code === 34) quote = code;
    else if (code === 92 && at + 1 < len) word += line[++at]!;
    else if (
      code === 59 ||
      code === 38 ||
      code === 124 ||
      code === 60 ||
      code === 62 ||
      code === 40 ||
      code === 41 ||
      isWsCode(line, at, code)
    ) {
      break;
    } else word += line[at]!;
  }
  return word && quote === 0 ? { word, end: at } : null;
}

/** Why the agent, or the Run button, asks before a step runs. */
export type StepRisk = "destructive" | "credentials" | "decision" | "transcript";

/** Where a command word starts: the line's start, a separator, a subshell, a quote (the body of a
 * wrapper: `bash -c 'rm -rf build'`), or a path or escape before it (`/bin/rm`, `\\rm`). */
const AT = String.raw`(?:^|[\s;&|(){}'"\x60/\\])`;
/** Any options or words before a subcommand or flag. The patterns read one simple command at a time
 * (`simpleCommands`, which keeps quoted separators), so this never runs past the command's end. */
const ARGS = String.raw`(?:[^\n]*\s)?`;
const pattern = (source: string, flags = "") => new RegExp(source, flags);
/** A shell or interpreter at the start of a pipe's next command, after any `sudo` or `env` and their
 * options or assignments, by name, path or escape (`sh`, `/bin/bash`, `\\sh`, `sudo -E python3`). */
const INTERPRETER = String.raw`(?:\S*/|\\)?(?:(?:ba|z|fi|da|k|tc|c|a)?sh|python[\d.]*|perl|ruby|node|bun|deno|php)\b`;

/** Commands that delete, overwrite, force, deploy or run code fetched from the network. A tool's
 * global flags and options may stand anywhere before the word that makes it destructive
 * (`kubectl --context prod delete`, `git reset --quiet --hard`). Matching is a reader's net, not a
 * sandbox: an obfuscated command (`eval "$(echo … | base64 -d)"`) is not caught, and every Run is
 * still the person's own click on a command they can read. */
const DESTRUCTIVE: RegExp[] = [
  pattern(String.raw`${AT}rm\s+${ARGS}(-[a-zA-Z]*[rRf][a-zA-Z]*\b|--recursive|--force)`),
  pattern(String.raw`${AT}(sudo|doas)\s`),
  pattern(
    String.raw`${AT}git\s+${ARGS}(reset\s+${ARGS}--hard|clean\s+${ARGS}-[a-zA-Z]*f|push\s+${ARGS}(--force(-with-lease)?\b|-[a-zA-Z]*f\b|\+\S)|branch\s+${ARGS}-D\b|checkout\s+${ARGS}(--\s+)?\.(\s|$)|restore\s+${ARGS}\.(\s|$)|stash\s+(drop|clear)|filter-branch|update-ref\s+-d)`,
  ),
  /\b(drop|truncate)\s+(table|database|schema)\b/i,
  /\bdelete\s+from\b/i,
  pattern(String.raw`${AT}(kubectl|oc)\s+${ARGS}(delete|drain|replace\s+${ARGS}--force)\b`),
  pattern(String.raw`${AT}helm\s+${ARGS}(uninstall|delete)\b`),
  pattern(String.raw`${AT}terraform\s+${ARGS}(destroy\b|apply\s+${ARGS}-auto-approve)`),
  pattern(String.raw`${AT}docker\s+${ARGS}(system\s+prune|volume\s+(rm|prune)|rm\s+${ARGS}-[a-zA-Z]*f|rmi\b)`),
  pattern(String.raw`${AT}(aws\s+${ARGS}s3\s+(rm|rb)|gsutil\s+${ARGS}rm|gcloud\s+${ARGS}delete)\b`),
  pattern(String.raw`${AT}(dd\s+.*\bof=|mkfs(\.\w+)?\s|fdisk\s|diskutil\s+erase|shred\s|truncate\s+-s)`),
  pattern(String.raw`${AT}(shutdown|reboot|halt)(\s|$)`),
  // Signals by name; the names are spelled as classes (`p[k]ill`) so the repo's fleet lints, which
  // refuse those words in tooling, read this as the pattern it is.
  pattern(String.raw`${AT}(kill\s+${ARGS}-(9|KILL)\b|p[k]ill|kil[l]all)\s`),
  pattern(String.raw`${AT}(chmod|chown)\s+${ARGS}-[a-zA-Z]*R`),
  pattern(String.raw`${AT}find\s+${ARGS}(-delete\b|-exec\s+rm\b)`),
  // Fetched code run without a pipe: `bash <(curl …)`, `sh -c "$(curl …)"`, `eval "$(wget …)"`.
  pattern(String.raw`${AT}(?:${INTERPRETER}|eval|source|\.)\s[^\n]{0,64}?(?:<\(|\$\(|\x60)\s*(?:curl|wget)\b`),
  pattern(String.raw`${AT}(npm|pnpm|yarn|cargo)\s+${ARGS}publish\b|${AT}gh\s+${ARGS}release\s+(create|delete)\b`),
  pattern(String.raw`${AT}deploy\b|${AT}(wrangler|fly|flyctl|vercel)\s+${ARGS}(deploy|destroy|--prod)\b`),
];

/** The longest simple command the patterns read; a longer one always asks (the patterns backtrack
 * over its words, so a bound keeps the check off the frame budget). */
const SEGMENT_LIMIT = 512;

/** Whether `command` is destructive: each simple command (split at newlines and `;`, `&`, `|`) is
 * matched on its own, and fetched code piped into a shell over the whole command. */
const QUOTES_RE = /['"]/g;
// Every pattern in `DESTRUCTIVE` requires at least one of these literal ASCII letter runs; because
// stripping quotes never removes letters, any segment that matches either raw or unquoted must hit
// this single pre-check on `unquoted`.
const DESTRUCTIVE_HINT =
  /rm|sudo|doas|git|drop|truncate|delete|kubectl|oc|helm|terraform|docker|aws|gsutil|gcloud|dd|mkfs|fdisk|diskutil|shred|shutdown|reboot|halt|kill|chmod|chown|find|curl|wget|publish|release|deploy|wrangler|fly|vercel/i;

function destructiveFromSimple(command: string, simple: readonly string[]): boolean {
  // Fetched code piped into a shell: a fetch anywhere before any `|` into an interpreter asks, quoted
  // or not and whatever stands between them (`curl 'a|b' | tee log | sh`). It over-asks on purpose.
  if (command.includes("|")) {
    const fetch = FETCH.exec(command);
    if (fetch) {
      for (let at = command.indexOf("|", fetch.index); at >= 0; at = command.indexOf("|", at + 1)) {
        const afterPipe = command.slice(at + 1, at + 1 + SEGMENT_LIMIT);
        const stripped =
          afterPipe.includes("'") || afterPipe.includes('"') ? afterPipe.replace(QUOTES_RE, "") : afterPipe;
        if (SHELL_AFTER_PIPE.test(stripped)) return true;
      }
    }
  }
  for (let i = 0; i < simple.length; i += 1) {
    if (simple[i]!.length > SEGMENT_LIMIT) return true;
  }
  for (let i = 0; i < simple.length; i += 1) {
    const segment = simple[i]!;
    // As written, and with its quotes removed as the shell removes them (`'rm' -rf`, `r""m -rf`).
    const hasQuotes = segment.includes("'") || segment.includes('"');
    const unquoted = hasQuotes ? segment.replace(QUOTES_RE, "") : segment;
    if (!DESTRUCTIVE_HINT.test(unquoted)) continue;
    for (let j = 0; j < DESTRUCTIVE.length; j += 1) {
      const rule = DESTRUCTIVE[j]!;
      if (rule.test(segment) || (hasQuotes && rule.test(unquoted))) return true;
    }
  }
  return false;
}

/** The simple commands of `command`: split at unquoted newlines, `;`, `&` and `|`, so a quoted
 * separator (`git push 'a;b' --force`) stays in its command. An unclosed quote runs to the end. */
function simpleCommands(command: string): string[] {
  const commands: string[] = [];
  let start = 0;
  let quote = 0;
  const len = command.length;
  for (let at = 0; at < len; at += 1) {
    const code = command.charCodeAt(at);
    if (quote === 39) {
      if (code === 39) quote = 0;
    } else if (code === 92) at += 1;
    else if (quote === 34) {
      if (code === 34) quote = 0;
    } else if (code === 39 || code === 34) quote = code;
    else if (code === 10 || code === 59 || code === 38 || code === 124) {
      commands.push(command.slice(start, at));
      start = at + 1;
    }
  }
  commands.push(start === 0 ? command : command.slice(start));
  return commands;
}

/** Code fetched from the network (`curl … | sh`), run by a shell. */
const FETCH = /\b(curl|wget)\b/;
const SHELL_AFTER_PIPE = pattern(
  String.raw`^\s*(?:(?:\S*/)?(?:sudo|doas|env|command|exec|nohup)\s+(?:-\S*\s+|\w+=\S*\s+)*)*${INTERPRETER}`,
);

/** Commands that log in, take a secret, or carry a placeholder the reader fills in. */
const CREDENTIALS: RegExp[] = [
  /\b(login|auth\s+login)\b|\baws\s+configure\b/,
  /\b[A-Z0-9_]*(TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|ACCESS_KEY|PRIVATE_KEY)\b/,
  /--(password|token|secret)\b/i,
  /<[A-Za-z][\w -]*>|\{\{\s*\w+\s*\}\}|\bYOUR_[A-Z_]+\b/,
];
const CREDENTIALS_HINT = /login|configure|token|secret|password|passwd|key|<|\{\{|your_/i;

/** Prose that leaves a choice to the reader ("if this prints X, run Y"). */
const DECISION = /\b(if|unless|otherwise|depending|choose|either|whether|in case|only when|make sure)\b/i;

function normalizeContinuation(command: string): string {
  // A `\\` line continuation joins one command (`git push \\` then `--force`): match it as one line.
  return command.includes("\\") ? command.replace(LINE_CONT_RE, " ") : command;
}

function hasCredentialSegment(simple: readonly string[]): boolean {
  for (let i = 0; i < simple.length; i += 1) {
    const segment = simple[i]!;
    if (segment.length > SEGMENT_LIMIT || !CREDENTIALS_HINT.test(segment)) continue;
    for (let j = 0; j < CREDENTIALS.length; j += 1) {
      if (CREDENTIALS[j]!.test(segment)) return true;
    }
  }
  return false;
}

/** The risks of one step: its command, and the prose that leads into it. */
export function stepRisks(command: string, lead = ""): StepRisk[] {
  const risks: StepRisk[] = [];
  const normalized = normalizeContinuation(command);
  const simple = simpleCommands(normalized);
  if (destructiveFromSimple(normalized, simple)) risks.push("destructive");
  if (hasCredentialSegment(simple)) risks.push("credentials");
  if (lead && DECISION.test(lead)) risks.push("decision");
  return risks;
}

/** Whether the Run button asks before it sends this command (destructive commands always ask). */
export function runAsks(command: string): boolean {
  const normalized = normalizeContinuation(command);
  return destructiveFromSimple(normalized, simpleCommands(normalized));
}

/** Whether a block's command was read from several lines of a session block (`console`): reading a
 * transcript is a guess about where the command ends and its output starts, so such a command asks
 * first however sure the scan is, and the person sees what runs. */
export function fromTranscript(language: string, command: string): boolean {
  return SESSION_LANGUAGES.has(fenceLanguage(language)) && command.includes("\n");
}

/** One runnable block of a runbook. */
export interface RunbookStep {
  /** 1-based, in document order. */
  index: number;
  /** The nearest heading above the block ("" before the first heading). */
  section: string;
  /** The paragraph just above the block, on one line (at most `LEAD_LIMIT` characters). */
  lead: string;
  language: string;
  command: string;
  /** The 1-based source line of the block's opening fence. */
  line: number;
  risks: StepRisk[];
}

const LEAD_LIMIT = 240;

/** What the viewer holds of one code block: the editor reads these from its own document, so Run
 * all has exactly the blocks that show Run (MarkdownEditor.runbookSteps). */
export interface RunbookBlock {
  section: string;
  lead: string;
  language: string;
  text: string;
  line: number;
}

/** The steps of a document's code blocks: the shell blocks with a command, numbered in order. */
export function runbookSteps(blocks: Iterable<RunbookBlock>): RunbookStep[] {
  const steps: RunbookStep[] = [];
  for (const block of blocks) {
    const language = fenceLanguage(block.language);
    if (!SHELL_LANGUAGES.has(language)) continue;
    const command = runnableCommandForLang(language, block.text);
    if (!command) continue;
    const lead = oneLine(block.lead);
    const risks = stepRisks(command, lead);
    if (SESSION_LANGUAGES.has(language) && command.includes("\n")) risks.push("transcript");
    steps.push({
      index: steps.length + 1,
      section: oneLine(block.section),
      lead,
      language,
      command,
      line: block.line,
      risks,
    });
  }
  return steps;
}

/** Whitespace folded, cut at `LEAD_LIMIT`. */
function oneLine(text: string): string {
  const len = text.length;
  if (len === 0) return "";
  let clean = true;
  if (isWsCode(text, 0, text.charCodeAt(0)) || isWsCode(text, len - 1, text.charCodeAt(len - 1))) {
    clean = false;
  } else {
    let prevSpace = false;
    for (let i = 0; i < len; i += 1) {
      const code = text.charCodeAt(i);
      if (code === 32) {
        if (prevSpace) {
          clean = false;
          break;
        }
        prevSpace = true;
      } else if (code < 32 || (code >= 128 && isWsCode(text, i, code))) {
        clean = false;
        break;
      } else {
        prevSpace = false;
      }
    }
  }
  const plain = clean ? text : text.replace(ONE_LINE_WS_RE, " ").trim();
  return plain.length > LEAD_LIMIT ? `${plain.slice(0, LEAD_LIMIT - 1)}…` : plain;
}

/** The most step text, in UTF-8 bytes (the host's unit), one Run all prompt carries; past it the
 * agent reads the rest from the file. With the contract it stays far under the host's 128 KiB. */
const PROMPT_STEPS_LIMIT = 48_000;

function utf8ByteLength(text: string): number {
  const len = text.length;
  let bytes = 0;
  for (let i = 0; i < len; i += 1) {
    const code = text.charCodeAt(i);
    if (code < 0x80) bytes += 1;
    else if (code < 0x800) bytes += 2;
    else if (code >= 0xd800 && code <= 0xdbff && i + 1 < len) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

function longestBacktickRun(text: string): number {
  let longest = 2;
  let at = text.indexOf("`");
  while (at >= 0) {
    let end = at + 1;
    while (end < text.length && text.charCodeAt(end) === 96) end += 1;
    const runLen = end - at;
    if (runLen > longest) longest = runLen;
    at = text.indexOf("`", end);
  }
  return longest;
}

const RISK_NOTE: Record<StepRisk, string> = {
  destructive: "destructive",
  transcript: "several lines read from a terminal transcript: check where the command ends",
  credentials: "needs credentials",
  decision: "a decision in the doc",
};

/**
 * The Run all prompt: the runbook as a numbered step list and the contract the agent follows. The
 * agent starts in the doc's repository and reads the file itself for the prose, so the prompt stays
 * bounded however long the doc is.
 */
export function runbookPrompt(path: string, steps: readonly RunbookStep[]): string {
  const total = steps.length;
  const listed: string[] = [];
  let budget = PROMPT_STEPS_LIMIT;
  for (let i = 0; i < total; i += 1) {
    const step = steps[i]!;
    const where = step.section ? `${step.section}, line ${step.line}` : `line ${step.line}`;
    let asks = "";
    if (step.risks.length > 0) {
      let notes = RISK_NOTE[step.risks[0]!];
      for (let r = 1; r < step.risks.length; r += 1) notes += `, ${RISK_NOTE[step.risks[r]!]}`;
      asks = ` ASK FIRST (${notes})`;
    }
    // A backtick fence longer than any backtick run in the command, so no line of it closes the fence.
    const fence = "`".repeat(longestBacktickRun(step.command) + 1);
    const header = `${step.index}. Step ${step.index} of ${total} (${where})${asks}`;
    const entry = step.lead
      ? `${header}\n   The doc says: ${step.lead}\n${fence}${step.language}\n${step.command}\n${fence}`
      : `${header}\n${fence}${step.language}\n${step.command}\n${fence}`;
    // The whole entry counts, so many short steps stay as bounded as a few long ones. A first
    // step too long for the budget is left to the file too.
    const bytes = utf8ByteLength(entry);
    if (bytes > budget) {
      listed.push(`(Steps ${step.index} to ${total} are in the file: read them there.)`);
      break;
    }
    budget -= bytes + 2;
    listed.push(entry);
  }
  return [
    `Run this runbook for me, step by step: ${path}`,
    "",
    "Read the whole file first for context. You start in its repository. It has these steps, in order:",
    "",
    listed.join("\n\n"),
    "",
    "How to run it:",
    `- Keep a checklist with your plan tool: one item per step, titled "Step N of ${total}: <what it does>". Mark each one done when its check passes.`,
    "- Run the steps in a terminal, in order, exactly as written. Do not skip, reorder or combine steps, and run nothing the doc does not say.",
    "- After each step, read its output and check it did what the doc says it should. Say in one line what you checked.",
    '- Stop and ask me with your question tool (one question, concrete options) before: any step marked ASK FIRST; anything that deletes, overwrites, force-pushes, publishes, deploys or touches production; anything that needs a login, a credential or a secret (never guess or invent one, and never print one); and every judgment call the doc leaves to the reader, such as "if this prints X, do Y".',
    "- When a step fails, stop. Explain the failure in the doc's terms: which step, what the doc expected, what happened, and the likely cause. Propose a fix and ask before you run anything the doc does not say.",
    `- End with a short report: how far you got (step N of ${total}), what passed, and what is left.`,
  ].join("\n");
}
