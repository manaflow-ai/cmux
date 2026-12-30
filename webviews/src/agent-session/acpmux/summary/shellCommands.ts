// A bounded walk over sanitized shell text. This is evidence extraction, not shell execution:
// literal predicates are known; external command statuses remain unknown. Never execute input.
type Status = boolean | undefined;
const invert = (value: Status): Status => (value === undefined ? undefined : !value);

const LINE_CONT_RE = /\\\n/g;
const TOKEN_RE = /&&|\|\||\$\(|[;\n&|()]|(?:(?:\\[^\s]|(?!\$\()[^\s;&|()]))+/g;
const UNICODE_WS_RE = /\s/;

const STOP_NONE: ReadonlySet<string> = new Set();
const STOP_THEN_FI: ReadonlySet<string> = new Set(["then", "fi"]);
const STOP_ELIF_ELSE_FI: ReadonlySet<string> = new Set(["elif", "else", "fi"]);
const STOP_FI: ReadonlySet<string> = new Set(["fi"]);
const STOP_DO_DONE: ReadonlySet<string> = new Set(["do", "done"]);
const STOP_DONE: ReadonlySet<string> = new Set(["done"]);
const STOP_RPAREN: ReadonlySet<string> = new Set([")"]);
const STOP_RBRACE: ReadonlySet<string> = new Set(["}"]);

function isListSeparator(token: string): boolean {
  const len = token.length;
  if (len === 1) {
    const c = token.charCodeAt(0);
    return c === 59 || c === 10 || c === 38 || c === 124; // ; \n & |
  }
  if (len === 2) {
    const c0 = token.charCodeAt(0);
    return (c0 === 38 && token.charCodeAt(1) === 38) || (c0 === 124 && token.charCodeAt(1) === 124); // && ||
  }
  return false;
}

function isSimpleCommandStop(token: string): boolean {
  const len = token.length;
  if (len === 1) {
    const c = token.charCodeAt(0);
    return c === 59 || c === 10 || c === 38 || c === 124 || c === 40 || c === 41; // ; \n & | ( )
  }
  if (len === 2) {
    const c0 = token.charCodeAt(0);
    return (c0 === 38 && token.charCodeAt(1) === 38) || (c0 === 124 && token.charCodeAt(1) === 124);
  }
  return false;
}

function isAsciiSpace(c: number): boolean {
  return c === 32 || (c >= 9 && c <= 13);
}

function isAsciiLetterOrUnderscore(c: number): boolean {
  return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95;
}

function isAsciiWordChar(c: number): boolean {
  return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95;
}

/// Matches `/^[A-Za-z_]\w*=$/` without regex.
function isAssignOnly(word: string): boolean {
  const len = word.length;
  if (len < 2 || word.charCodeAt(len - 1) !== 61) return false;
  if (!isAsciiLetterOrUnderscore(word.charCodeAt(0))) return false;
  for (let i = 1; i < len - 1; i += 1) {
    if (!isAsciiWordChar(word.charCodeAt(i))) return false;
  }
  return true;
}

/// Matches `/^[A-Za-z_]\w*=/` on `text[start..end)` without regex or slice.
function isAssignPrefixRange(text: string, start: number, end: number): boolean {
  if (end - start < 2 || !isAsciiLetterOrUnderscore(text.charCodeAt(start))) return false;
  for (let i = start + 1; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 61) return true;
    if (!isAsciiWordChar(c)) return false;
  }
  return false;
}

/// Matches `/^\d+(?:\.\d+)?[smhd]?$/` on `text[start..end)` without regex.
function isDurationRange(text: string, start: number, end: number): boolean {
  if (start >= end) return false;
  let last = end;
  const tail = text.charCodeAt(last - 1);
  if (tail === 115 || tail === 109 || tail === 104 || tail === 100) {
    // s, m, h, d
    last -= 1;
    if (last <= start) return false;
  }
  let i = start;
  const intStart = i;
  while (i < last) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) break;
    i += 1;
  }
  if (i === intStart) return false;
  if (i === last) return true;
  if (text.charCodeAt(i) !== 46) return false;
  i += 1;
  if (i >= last) return false;
  while (i < last) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) return false;
    i += 1;
  }
  return true;
}

/// Single-pass linear-time ASCII tokenizer matching `TOKEN_RE` identically (non-ASCII falls back to `TOKEN_RE`).
function tokenizeShell(text: string): string[] {
  const tokens: string[] = [];
  const n = text.length;
  let i = 0;
  while (i < n) {
    const c = text.charCodeAt(i);
    if (c >= 128) return text.match(TOKEN_RE) ?? [];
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
      if (i + 1 < n && text.charCodeAt(i + 1) === 38) {
        tokens.push("&&");
        i += 2;
      } else {
        tokens.push("&");
        i += 1;
      }
      continue;
    }
    if (c === 124 /* | */) {
      if (i + 1 < n && text.charCodeAt(i + 1) === 124) {
        tokens.push("||");
        i += 2;
      } else {
        tokens.push("|");
        i += 1;
      }
      continue;
    }
    if (c === 36 /* $ */ && i + 1 < n && text.charCodeAt(i + 1) === 40 /* ( */) {
      tokens.push("$(");
      i += 2;
      continue;
    }
    if (c === 59 /* ; */) {
      tokens.push(";");
      i += 1;
      continue;
    }
    if (c === 40 /* ( */) {
      tokens.push("(");
      i += 1;
      continue;
    }
    if (c === 41 /* ) */) {
      tokens.push(")");
      i += 1;
      continue;
    }
    const start = i;
    while (i < n) {
      const ch = text.charCodeAt(i);
      if (ch >= 128) return text.match(TOKEN_RE) ?? [];
      if (ch === 92 /* \ */) {
        if (i + 1 < n) {
          const nextCh = text.charCodeAt(i + 1);
          if (nextCh >= 128) return text.match(TOKEN_RE) ?? [];
          if (!isAsciiSpace(nextCh)) {
            i += 2;
            continue;
          }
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
        (ch === 36 && i + 1 < n && text.charCodeAt(i + 1) === 40)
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
  const tokenLen = tokens.length;
  const commands: string[] = [];
  let at = 0;
  let compoundNegate = false;
  const list = (active: boolean, stops: ReadonlySet<string>, depth: number): Status => {
    if (depth > 64) {
      at = tokenLen;
      return undefined;
    }
    const hasStops = stops.size > 0;
    let status: Status;
    let operator = ";";
    while (at < tokenLen) {
      const token = tokens[at]!;
      if (hasStops && stops.has(token)) break;
      if (isListSeparator(token)) {
        if (token !== "\n" || (operator !== "&&" && operator !== "||")) operator = token;
        at += 1;
        continue;
      }
      const runs = active && (operator === "&&" ? status !== false : operator === "||" ? status !== true : true);
      const previous = at;
      let result = compound(runs, depth + 1);
      const firstNegate = compoundNegate;
      // A short-circuit guard applies to every component of the following pipeline.
      while (at < tokenLen && tokens[at] === "|") {
        at += 1;
        while (at < tokenLen && tokens[at] === "\n") at += 1;
        result = compound(runs, depth + 1);
      }
      if (firstNegate) result = invert(result);
      if (operator === "&&") {
        status = status === false || result === false ? false : status === true && result === true ? true : undefined;
      } else if (operator === "||") {
        status = status === true || result === true ? true : status === false && result === false ? false : undefined;
      } else status = result;
      operator = ";";
      if (at === previous) at += 1;
    }
    return status;
  };
  const compound = (active: boolean, depth: number): Status => {
    let negate = false;
    while (at < tokenLen && tokens[at] === "!") {
      negate = !negate;
      at += 1;
    }
    let status: Status;
    const head = tokens[at];
    if (head === "if") {
      at += 1;
      let remaining = active;
      let hasOutcome = false;
      let firstOutcome: Status;
      let allSame = true;
      const recordOutcome = (value: Status) => {
        if (!hasOutcome) {
          hasOutcome = true;
          firstOutcome = value;
        } else if (value !== firstOutcome) {
          allSame = false;
        }
      };
      while (at < tokenLen) {
        const condition = list(remaining, STOP_THEN_FI, depth);
        if (tokens[at] !== "then") {
          if (remaining) recordOutcome(undefined);
          if (tokens[at] === "fi") at += 1;
          break;
        }
        at += 1;
        const body = list(remaining && condition !== false, STOP_ELIF_ELSE_FI, depth);
        if (remaining && condition !== false) recordOutcome(body);
        if (condition === true) remaining = false;
        if (tokens[at] === "elif") {
          at += 1;
          continue;
        }
        if (tokens[at] === "else") {
          at += 1;
          const other = list(remaining, STOP_FI, depth);
          if (remaining) recordOutcome(other);
          remaining = false;
        }
        if (tokens[at] === "fi") at += 1;
        break;
      }
      // An unmatched if succeeds. Combine all reachable arm results, retaining
      // certainty only when every possible path has the same status.
      if (remaining) recordOutcome(true);
      status = hasOutcome && allSame ? firstOutcome : undefined;
    } else if (head === "for" || head === "while" || head === "until") {
      const loop = tokens[at++]!;
      let runs = active;
      if (loop === "for") {
        // The variable and iterable are data, not executable commands. An explicitly
        // empty iterable never enters the body; positional arguments remain unknown.
        let headerLen = 0;
        let secondWord: string | undefined;
        while (at < tokenLen) {
          const t = tokens[at]!;
          if (t === ";" || t === "\n" || t === "do") break;
          if (headerLen === 1) secondWord = t;
          headerLen += 1;
          at += 1;
        }
        if (secondWord === "in" && headerLen === 2) runs = false;
        while (at < tokenLen && (tokens[at] === ";" || tokens[at] === "\n")) at += 1;
      } else {
        const condition = list(active, STOP_DO_DONE, depth);
        runs = active && (loop === "while" ? condition !== false : condition !== true);
      }
      if (tokens[at] === "do") {
        at += 1;
        list(runs, STOP_DONE, depth);
        if (tokens[at] === "done") at += 1;
      }
      // A loop may execute multiple times; retain no unsupported exit-status certainty.
      status = runs ? undefined : true;
    } else if (head === "(") {
      at += 1;
      status = list(active, STOP_RPAREN, depth);
      if (tokens[at] === ")") at += 1;
    } else if (head === "{") {
      at += 1;
      status = list(active, STOP_RBRACE, depth);
      if (tokens[at] === "}") at += 1;
    } else if (head === "}") {
      at += 1;
      status = undefined;
    } else {
      let firstWord: string | undefined;
      let joined = "";
      let wordCount = 0;
      let substitutionStatus: Status;
      let allAssignOrSub = true;
      while (at < tokenLen && !isSimpleCommandStop(tokens[at]!)) {
        let word: string;
        if (tokens[at] === "$(") {
          at += 1;
          substitutionStatus = list(active, STOP_RPAREN, depth);
          if (tokens[at] === ")") at += 1;
          word = "$()";
        } else {
          word = tokens[at++]!;
          if (allAssignOrSub && !isAssignOnly(word)) allAssignOrSub = false;
        }
        if (wordCount === 0) {
          firstWord = word;
          if (active) joined = negate ? `! ${word}` : word;
        } else if (active) {
          joined += ` ${word}`;
        }
        wordCount += 1;
      }
      if (wordCount === 0) {
        status = undefined;
      } else {
        if (active) commands.push(joined);
        if (wordCount === 1 && (firstWord === "true" || firstWord === "false" || firstWord === ":")) {
          status = firstWord !== "false";
        } else {
          status = allAssignOrSub ? substitutionStatus : undefined;
        }
      }
    }
    compoundNegate = negate;
    return status;
  };
  list(true, STOP_NONE, 0);
  return commands;
}

function isWsAt(text: string, i: number): boolean {
  const c = text.charCodeAt(i);
  if (c <= 32) return isAsciiSpace(c);
  if (c < 128) return false;
  return UNICODE_WS_RE.test(text[i]!);
}

// Peel known wrappers by their argument grammar, so `timeout 60 echo gh ...` stays echo.
export function isPullRequestCommand(command: string): boolean {
  if (!command.includes("gh")) return false;
  const len = command.length;
  let cursor = 0;
  while (cursor < len) {
    while (cursor < len && isWsAt(command, cursor)) cursor += 1;
    if (cursor >= len) break;
    const start = cursor;
    while (cursor < len && !isWsAt(command, cursor)) cursor += 1;
    const end = cursor;
    let nameStart = start;
    for (let i = end - 1; i >= start; i -= 1) {
      if (command.charCodeAt(i) === 47) {
        nameStart = i + 1;
        break;
      }
    }
    const nameLen = end - nameStart;
    const c0 = nameLen > 0 ? command.charCodeAt(nameStart) : 0;
    let nameKind = 0; // 1=env, 2=command/time, 3=nohup, 4=timeout
    if (
      nameLen === 3 &&
      c0 === 101 &&
      command.charCodeAt(nameStart + 1) === 110 &&
      command.charCodeAt(nameStart + 2) === 118
    ) {
      nameKind = 1;
    } else if (
      nameLen === 4 &&
      c0 === 116 &&
      command.charCodeAt(nameStart + 1) === 105 &&
      command.charCodeAt(nameStart + 2) === 109 &&
      command.charCodeAt(nameStart + 3) === 101
    ) {
      nameKind = 2;
    } else if (nameLen === 5 && c0 === 110 && command.slice(nameStart, end) === "nohup") {
      nameKind = 3;
    } else if (nameLen === 7) {
      if (c0 === 99 && command.slice(nameStart, end) === "command") nameKind = 2;
      else if (c0 === 116 && command.slice(nameStart, end) === "timeout") nameKind = 4;
    }
    if (nameKind === 1 || nameKind === 2 || nameKind === 3 || isAssignPrefixRange(command, start, end)) {
      if (nameKind === 1) {
        while (cursor < len) {
          let p = cursor;
          while (p < len && isWsAt(command, p)) p += 1;
          if (p >= len || command.charCodeAt(p) !== 45) break;
          const optStart = p;
          while (p < len && !isWsAt(command, p)) p += 1;
          cursor = p;
          const optLen = p - optStart;
          if (optLen === 2 && command.charCodeAt(optStart + 1) === 45) break; // --
          if (optLen === 1) continue; // -
          if (optLen === 2) {
            const c1 = command.charCodeAt(optStart + 1);
            if (c1 === 117 || c1 === 67) {
              // -u, -C
              while (cursor < len && isWsAt(command, cursor)) cursor += 1;
              while (cursor < len && !isWsAt(command, cursor)) cursor += 1;
              continue;
            }
            if (c1 === 105) continue; // -i
            return false;
          }
          const option = command.slice(optStart, p);
          if (option === "--unset" || option === "--chdir") {
            while (cursor < len && isWsAt(command, cursor)) cursor += 1;
            while (cursor < len && !isWsAt(command, cursor)) cursor += 1;
          } else if (
            option !== "--ignore-environment" &&
            !option.startsWith("--unset=") &&
            !option.startsWith("--chdir=")
          ) {
            return false;
          }
        }
      } else if (nameKind === 2) {
        let p = cursor;
        while (p < len && isWsAt(command, p)) p += 1;
        if (
          p + 2 <= len &&
          command.charCodeAt(p) === 45 &&
          command.charCodeAt(p + 1) === 112 &&
          (p + 2 === len || isWsAt(command, p + 2))
        ) {
          cursor = p + 2;
          p = cursor;
          while (p < len && isWsAt(command, p)) p += 1;
        }
        if (
          p + 2 <= len &&
          command.charCodeAt(p) === 45 &&
          command.charCodeAt(p + 1) === 45 &&
          (p + 2 === len || isWsAt(command, p + 2))
        ) {
          cursor = p + 2;
        }
      } else if (nameKind === 3) {
        let p = cursor;
        while (p < len && isWsAt(command, p)) p += 1;
        if (
          p + 2 <= len &&
          command.charCodeAt(p) === 45 &&
          command.charCodeAt(p + 1) === 45 &&
          (p + 2 === len || isWsAt(command, p + 2))
        ) {
          cursor = p + 2;
        }
      }
      continue;
    }
    if (end - start <= 3 && command.charCodeAt(start) === 36) {
      if (
        (end - start === 2 && command.charCodeAt(start + 1) === 40) ||
        (end - start === 3 && command.charCodeAt(start + 1) === 40 && command.charCodeAt(start + 2) === 41)
      ) {
        continue;
      }
    }
    if (nameKind !== 4) {
      if (nameLen === 2) return c0 === 103 && command.charCodeAt(nameStart + 1) === 104;
      if (nameLen === 9) return command.slice(nameStart, end) === "glaeda-gh";
      if (nameLen === 14) return command.slice(nameStart, end) === "gh-merge-green";
      return false;
    }
    while (cursor < len) {
      let p = cursor;
      while (p < len && isWsAt(command, p)) p += 1;
      if (p >= len || command.charCodeAt(p) !== 45) break;
      const optStart = p;
      while (p < len && !isWsAt(command, p)) p += 1;
      cursor = p;
      const optLen = p - optStart;
      if (optLen === 2 && command.charCodeAt(optStart + 1) === 45) break; // --
      if (optLen === 2) {
        const c1 = command.charCodeAt(optStart + 1);
        if (c1 === 107 || c1 === 115) {
          // -k, -s
          while (cursor < len && isWsAt(command, cursor)) cursor += 1;
          while (cursor < len && !isWsAt(command, cursor)) cursor += 1;
          continue;
        }
        if (c1 === 118 || c1 === 112) continue; // -v, -p
        return false;
      }
      const option = command.slice(optStart, p);
      if (option === "--kill-after" || option === "--signal") {
        while (cursor < len && isWsAt(command, cursor)) cursor += 1;
        while (cursor < len && !isWsAt(command, cursor)) cursor += 1;
      } else if (
        option !== "--foreground" &&
        option !== "--preserve-status" &&
        option !== "--verbose" &&
        !option.startsWith("--kill-after=") &&
        !option.startsWith("--signal=")
      ) {
        return false;
      }
    }
    while (cursor < len && isWsAt(command, cursor)) cursor += 1;
    if (cursor >= len) return false;
    const durStart = cursor;
    while (cursor < len && !isWsAt(command, cursor)) cursor += 1;
    if (!isDurationRange(command, durStart, cursor)) return false;
  }
  return false;
}
