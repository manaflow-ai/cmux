// A bounded walk over sanitized shell text. This is evidence extraction, not shell execution:
// literal predicates are known; external command statuses remain unknown. Never execute input.
type Status = boolean | undefined;
const invert = (value: Status): Status => (value === undefined ? undefined : !value);

const LINE_CONT_RE = /\\\n/g;
const TOKEN_RE = /&&|\|\||\$\(|[;\n&|()]|(?:(?:\\[^\s]|(?!\$\()[^\s;&|()]))+/g;
const ASSIGN_ONLY_RE = /^[A-Za-z_]\w*=$/;
const ASSIGN_PREFIX_RE = /^[A-Za-z_]\w*=/;
const WHITESPACE_RE = /\s+/;
const ENV_EQ_RE = /^--(?:unset|chdir)=/;
const TIMEOUT_EQ_RE = /^--(?:kill-after|signal)=/;
const DURATION_RE = /^\d+(?:\.\d+)?[smhd]?$/;

const STOP_NONE: ReadonlySet<string> = new Set();
const STOP_THEN_FI: ReadonlySet<string> = new Set(["then", "fi"]);
const STOP_ELIF_ELSE_FI: ReadonlySet<string> = new Set(["elif", "else", "fi"]);
const STOP_FI: ReadonlySet<string> = new Set(["fi"]);
const STOP_DO_DONE: ReadonlySet<string> = new Set(["do", "done"]);
const STOP_DONE: ReadonlySet<string> = new Set(["done"]);
const STOP_RPAREN: ReadonlySet<string> = new Set([")"]);
const STOP_RBRACE: ReadonlySet<string> = new Set(["}"]);

function isListSeparator(token: string): boolean {
  return token === ";" || token === "\n" || token === "&" || token === "&&" || token === "||" || token === "|";
}

function isSimpleCommandStop(token: string): boolean {
  return (
    token === ";" ||
    token === "\n" ||
    token === "&" ||
    token === "&&" ||
    token === "||" ||
    token === "|" ||
    token === "(" ||
    token === ")"
  );
}

function isAsciiText(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 128) return false;
  }
  return true;
}

function isAsciiSpace(c: number): boolean {
  return c === 32 || (c >= 9 && c <= 13);
}

/// Linear-time ASCII tokenizer matching `TOKEN_RE` identically (non-ASCII falls back to `TOKEN_RE`).
function tokenizeShell(text: string): string[] {
  if (!isAsciiText(text)) return text.match(TOKEN_RE) ?? [];
  const tokens: string[] = [];
  const n = text.length;
  let i = 0;
  while (i < n) {
    const c = text.charCodeAt(i);
    if (c === 10 /* \n */) {
      tokens.push("\n");
      i += 1;
      continue;
    }
    if (c === 32 || c === 9 || c === 11 || c === 12 || c === 13) {
      i += 1;
      continue;
    }
    if (c === 38 /* & */) {
      if (text.charCodeAt(i + 1) === 38) {
        tokens.push("&&");
        i += 2;
      } else {
        tokens.push("&");
        i += 1;
      }
      continue;
    }
    if (c === 124 /* | */) {
      if (text.charCodeAt(i + 1) === 124) {
        tokens.push("||");
        i += 2;
      } else {
        tokens.push("|");
        i += 1;
      }
      continue;
    }
    if (c === 36 /* $ */ && text.charCodeAt(i + 1) === 40 /* ( */) {
      tokens.push("$(");
      i += 2;
      continue;
    }
    if (c === 59 /* ; */ || c === 40 /* ( */ || c === 41 /* ) */) {
      tokens.push(text[i]!);
      i += 1;
      continue;
    }
    const start = i;
    while (i < n) {
      const ch = text.charCodeAt(i);
      if (ch === 92 /* \ */) {
        if (i + 1 < n && !isAsciiSpace(text.charCodeAt(i + 1))) {
          i += 2;
          continue;
        }
        // Bare `\` before whitespace or EOF matches `(?!\$\()[^\s;&|()]` as 1 char.
        i += 1;
        continue;
      }
      if (
        isAsciiSpace(ch) ||
        ch === 59 ||
        ch === 38 ||
        ch === 124 ||
        ch === 40 ||
        ch === 41 ||
        (ch === 36 && text.charCodeAt(i + 1) === 40)
      ) {
        break;
      }
      i += 1;
    }
    if (i > start) tokens.push(text.slice(start, i));
  }
  return tokens;
}

export function shellCommands(text: string): string[] {
  if (text.includes("\\\n")) text = text.replace(LINE_CONT_RE, "");
  const tokens = tokenizeShell(text);
  const commands: string[] = [];
  let at = 0;
  const list = (active: boolean, stops: ReadonlySet<string>, depth: number): Status => {
    if (depth > 64) {
      at = tokens.length;
      return undefined;
    }
    let status: Status;
    let operator = ";";
    while (at < tokens.length && !stops.has(tokens[at]!)) {
      const token = tokens[at]!;
      if (isListSeparator(token)) {
        if (token !== "\n" || (operator !== "&&" && operator !== "||")) operator = token;
        at++;
        continue;
      }
      const runs = active && (operator === "&&" ? status !== false : operator === "||" ? status !== true : true);
      const previous = at;
      const first = compound(runs, depth + 1);
      let result = first.status;
      // A short-circuit guard applies to every component of the following pipeline.
      while (tokens[at] === "|") {
        at++;
        while (tokens[at] === "\n") at++;
        result = compound(runs, depth + 1).status;
      }
      if (first.negate) result = invert(result);
      if (operator === "&&") {
        status = status === false || result === false ? false : status === true && result === true ? true : undefined;
      } else if (operator === "||") {
        status = status === true || result === true ? true : status === false && result === false ? false : undefined;
      } else status = result;
      operator = ";";
      if (at === previous) at++;
    }
    return status;
  };
  const compound = (active: boolean, depth: number): { status: Status; negate: boolean } => {
    let negate = false;
    while (tokens[at] === "!") {
      negate = !negate;
      at++;
    }
    let status: Status;
    const head = tokens[at];
    if (head === "if") {
      at++;
      let remaining = active;
      const outcomes: Status[] = [];
      while (at < tokens.length) {
        const condition = list(remaining, STOP_THEN_FI, depth);
        if (tokens[at] !== "then") {
          if (remaining) outcomes.push(undefined);
          if (tokens[at] === "fi") at++;
          break;
        }
        at++;
        const body = list(remaining && condition !== false, STOP_ELIF_ELSE_FI, depth);
        if (remaining && condition !== false) outcomes.push(body);
        if (condition === true) remaining = false;
        if (tokens[at] === "elif") {
          at++;
          continue;
        }
        if (tokens[at] === "else") {
          at++;
          const other = list(remaining, STOP_FI, depth);
          if (remaining) outcomes.push(other);
          remaining = false;
        }
        if (tokens[at] === "fi") at++;
        break;
      }
      // An unmatched if succeeds. Combine all reachable arm results, retaining
      // certainty only when every possible path has the same status.
      if (remaining) outcomes.push(true);
      let allSame = outcomes.length > 0;
      const firstOutcome = outcomes[0];
      for (let i = 1; i < outcomes.length; i += 1) {
        if (outcomes[i] !== firstOutcome) {
          allSame = false;
          break;
        }
      }
      status = allSame ? firstOutcome : undefined;
    } else if (head === "for" || head === "while" || head === "until") {
      const loop = tokens[at++]!;
      let runs = active;
      if (loop === "for") {
        // The variable and iterable are data, not executable commands. An explicitly
        // empty iterable never enters the body; positional arguments remain unknown.
        let headerLen = 0;
        let secondWord: string | undefined;
        while (at < tokens.length) {
          const t = tokens[at]!;
          if (t === ";" || t === "\n" || t === "do") break;
          if (headerLen === 1) secondWord = t;
          headerLen += 1;
          at += 1;
        }
        if (secondWord === "in" && headerLen === 2) runs = false;
        while (tokens[at] === ";" || tokens[at] === "\n") at++;
      } else {
        const condition = list(active, STOP_DO_DONE, depth);
        runs = active && (loop === "while" ? condition !== false : condition !== true);
      }
      if (tokens[at] === "do") {
        at++;
        list(runs, STOP_DONE, depth);
        if (tokens[at] === "done") at++;
      }
      // A loop may execute multiple times; retain no unsupported exit-status certainty.
      status = runs ? undefined : true;
    } else if (head === "(") {
      at++;
      status = list(active, STOP_RPAREN, depth);
      if (tokens[at] === ")") at++;
    } else if (head === "{") {
      at++;
      status = list(active, STOP_RBRACE, depth);
      if (tokens[at] === "}") at++;
    } else if (head === "}") {
      at++;
      status = undefined;
    } else {
      const words: string[] = [];
      let substitutionStatus: Status;
      while (at < tokens.length && !isSimpleCommandStop(tokens[at]!)) {
        if (tokens[at] === "$(") {
          at++;
          substitutionStatus = list(active, STOP_RPAREN, depth);
          if (tokens[at] === ")") at++;
          words.push("$()");
        } else words.push(tokens[at++]!);
      }
      if (active && words.length > 0) {
        const joined = words.length === 1 ? words[0]! : words.join(" ");
        commands.push(negate ? `! ${joined}` : joined);
      }
      if (words.length === 1 && (words[0] === "true" || words[0] === "false" || words[0] === ":")) {
        status = words[0] !== "false";
      } else if (words.length > 0) {
        let allAssignOrSub = true;
        for (let i = 0; i < words.length; i += 1) {
          const word = words[i]!;
          if (word !== "$()" && !ASSIGN_ONLY_RE.test(word)) {
            allAssignOrSub = false;
            break;
          }
        }
        status = allAssignOrSub ? substitutionStatus : undefined;
      } else {
        status = undefined;
      }
    }
    return { status, negate };
  };
  list(true, STOP_NONE, 0);
  return commands;
}

// Peel known wrappers by their argument grammar, so `timeout 60 echo gh ...` stays echo.
export function isPullRequestCommand(command: string): boolean {
  if (!command.includes("gh")) return false;
  const words = command.trim().split(WHITESPACE_RE);
  let at = 0;
  while (at < words.length) {
    const word = words[at]!;
    const slash = word.lastIndexOf("/");
    const name = slash < 0 ? word : word.slice(slash + 1);
    if (name === "env" || name === "command" || name === "nohup" || name === "time" || ASSIGN_PREFIX_RE.test(word)) {
      at++;
      if (name === "env") {
        while (words[at]?.startsWith("-")) {
          const option = words[at++]!;
          if (option === "--") break;
          if (option === "-u" || option === "--unset" || option === "-C" || option === "--chdir") at++;
          else if (option !== "-" && option !== "-i" && option !== "--ignore-environment" && !ENV_EQ_RE.test(option))
            return false;
        }
      } else if (name === "time" || name === "command") {
        if (words[at] === "-p") at++;
        if (words[at] === "--") at++;
      } else if (name === "nohup" && words[at] === "--") at++;
      continue;
    }
    if (word === "$(" || word === "$()") {
      at++;
      continue;
    }
    if (name !== "timeout") return name === "gh" || name === "glaeda-gh" || name === "gh-merge-green";
    at++;
    while (words[at]?.startsWith("-")) {
      const option = words[at++]!;
      if (option === "--") break;
      if (option === "-k" || option === "-s" || option === "--kill-after" || option === "--signal") at++;
      else if (
        option !== "--foreground" &&
        option !== "--preserve-status" &&
        option !== "--verbose" &&
        option !== "-v" &&
        option !== "-p" &&
        !TIMEOUT_EQ_RE.test(option)
      )
        return false;
    }
    if (!DURATION_RE.test(words[at++] ?? "")) return false;
  }
  return false;
}
