// A shell command's structure, for the labels a row, the live line and a note draw (shortCommand.ts,
// commandActions.ts). Leo, 2026-11-07, on a row that read "Ran 0*.mov) …" for
// `V=$(ls "…/0/"*.mov); ffmpeg … | python3 -c "…"`: "It only showed the zero asterisk dot MOV,
// which is worse than, like, ran whatever." A command splits into its steps (`;`, `&&`, `||`,
// newlines, subshells and `{ …; }` groups), never inside quotes, `$(…)`, backticks or a heredoc's
// body; a step splits into its pipeline's stages and words. A step that only feeds a later one (an
// assignment from `$(ls …)`, an `echo`, a `cd`) is plumbing, so the step that does the work names
// the command. No step is cut into a fragment: a word is whole or left out.
import { isPlainCd } from "./commandFolder";

export type Word = { text: string; raw: string; start: number; end: number };

// ---------------------------------------------------------------------------------------------
// Steps.

/// Words that open or close a compound command; what follows `if`, `while`, `do` is a command.
const KEYWORD_PREFIX = /^(?:if|then|else|elif|do|while|until|!)\s+/;
const KEYWORD_ALONE = /^(?:fi|done|esac|then|else|do|\{|\}|\(|\))$/;
/// A loop's or case's header: its words are a list, not a command.
const HEADER = /^(?:for|select|case)\s/;

/// A heredoc's start in a step: `<<EOF`, `<<-'EOF'`, `<< "EOF"`, never a here-string (`<<<`).
const HEREDOC_STICKY = /<<(-?)[ \t]*(?:'([^'\n]*)'|"([^"\n]*)"|\\?([A-Za-z_][\w.-]*))/y;

const WS_CHAR_RE = /\s/;
const PLAIN_LOOP_WORD_UNSAFE_RE = /[$`*?[]/;
const DONE_PREFIX_RE = /^done(?:\s|$)/;
const GROUP_BRACE_START_RE = /^\{\s/;
const GROUP_BRACE_END_RE = /(?:^|[\s;])$/;

function isWsCode(code: number, text: string, at: number): boolean {
  if (code <= 32) return code === 32 || (code >= 9 && code <= 13);
  if (code < 128) return false;
  return WS_CHAR_RE.test(text[at]!);
}

/// Whether `code` can start any shell compound keyword, loop header, `done`, or group (`(`, `{`).
function mayStartCompound(code: number): boolean {
  switch (code) {
    case 33: // !
    case 40: // (
    case 41: // )
    case 99: // c (case)
    case 100: // d (do, done)
    case 101: // e (else, elif, esac)
    case 102: // f (for, fi)
    case 105: // i (if)
    case 115: // s (select)
    case 116: // t (then)
    case 117: // u (until)
    case 119: // w (while)
    case 123: // {
    case 125: // }
      return true;
    default:
      return false;
  }
}

/// The command's steps, in order, with heredoc bodies and comments left out (a heredoc's marker
/// stays on its step). A subshell or `{ …; }` group is its own steps; `if`/`while`/`do` before a
/// command go, and `for … in`, `fi`, `done` are no steps.
export function splitSteps(command: string): string[] {
  return loopSteps(command).steps;
}

/// A `for NAME in WORDS` loop around a step: the words its variable takes, one per pass (undefined
/// when a word is not a plain value: a `$(…)`, a `$VAR`, a glob). A `while`/`until`/`select` loop
/// binds nothing the line names (`name` undefined) and only keeps `done` paired.
export type Loop = { name?: string; values?: string[] };

const FOR_HEADER = /^for\s+([A-Za-z_]\w*)\s+in\s+([\s\S]*)$/;
const OTHER_LOOP = /^(?:while|until|select|for)\s/;

/// `splitSteps`, with the loops each step runs inside (outermost first): `for f in a b; do cat
/// "$f"; done` is the step `cat "$f"` inside the loop `f` over `a`, `b` (Leo, 2026-11-21, on a
/// row that read "Read $f": "this is not a good enough tool call heading that we have derived").
export function loopSteps(command: string, open: Loop[] = [], bodies?: string[]): { steps: string[]; loops: Loop[][] } {
  const steps: string[] = [];
  const loops: Loop[][] = [];
  const stack = open.length > 0 ? [...open] : [];
  // Where each loop this call opened began in `steps`, innermost last.
  const starts: number[] = [];
  const raw = rawSteps(command, bodies);
  for (let r = 0; r < raw.length; r += 1) {
    let text = raw[r]!.trim();
    if (!text) continue;
    if (!mayStartCompound(text.charCodeAt(0))) {
      steps.push(text);
      loops.push(stack.length > 0 ? [...stack] : []);
      continue;
    }
    const header = text.charCodeAt(0) === 102 /* f */ ? FOR_HEADER.exec(text) : null;
    if (!header && OTHER_LOOP.test(text)) {
      stack.push({});
      starts.push(steps.length);
    }
    while (text.length > 0 && mayStartCompound(text.charCodeAt(0)) && KEYWORD_PREFIX.test(text)) {
      text = text.replace(KEYWORD_PREFIX, "").trim();
    }
    if (header) {
      const rawWords = shellWords(header[2]!);
      const values: string[] = [];
      let plain = true;
      for (let i = 0; i < rawWords.length; i += 1) {
        const word = rawWords[i]!;
        if (word === "|") continue;
        if (plain && PLAIN_LOOP_WORD_UNSAFE_RE.test(word.raw)) plain = false;
        if (plain) values.push(word.text);
      }
      stack.push({ name: header[1]!, values: plain ? values : undefined });
      starts.push(steps.length);
      continue;
    }
    // The loop ends at `done`. What follows it applies to every step inside: `done | sh` runs what
    // they printed and `done > out` writes it, so each step carries it on to the same checks a
    // pipeline or a write gets (`cat "$f" | sh` is no read); `done | head` only trims it.
    if (text.charCodeAt(0) === 100 /* d */ && DONE_PREFIX_RE.test(text)) {
      if (stack.length > open.length) {
        stack.pop();
        const from = starts.pop() ?? steps.length;
        const after = text.slice(4).trim();
        if (after) for (let at = from; at < steps.length; at += 1) steps[at] = `${steps[at]} ${after}`;
      }
      continue;
    }
    if (!text || KEYWORD_ALONE.test(text) || HEADER.test(text)) continue;
    const group = groupBody(text);
    if (group !== undefined) {
      const inner = loopSteps(group, stack);
      for (let i = 0; i < inner.steps.length; i += 1) {
        steps.push(inner.steps[i]!);
        loops.push(inner.loops[i]!);
      }
    } else {
      steps.push(text);
      loops.push(stack.length > 0 ? [...stack] : []);
    }
  }
  return { steps, loops };
}

/// `( … )` or `{ …; }` around a whole step: its inside.
function groupBody(step: string): string | undefined {
  const first = step.charCodeAt(0);
  if (first === 40 /* ( */ && step.charCodeAt(1) !== 40 && closes(step, 0) === step.length - 1) {
    return step.slice(1, -1);
  }
  if (
    first === 123 /* { */ &&
    step.charCodeAt(step.length - 1) === 125 /* } */ &&
    GROUP_BRACE_START_RE.test(step) &&
    GROUP_BRACE_END_RE.test(step.slice(0, -1))
  ) {
    return step.slice(1, -1);
  }
  return undefined;
}

/// The index of the `)` that closes the `(` at `open`, quotes and nesting respected.
function closes(text: string, open: number): number {
  let depth = 0;
  const len = text.length;
  for (let i = open; i < len; i += 1) {
    const code = text.charCodeAt(i);
    if (code === 92 /* \ */) i += 1;
    else if (code === 39 /* ' */ || code === 34 /* " */ || code === 96 /* ` */) i = quoteEnd(text, i);
    else if (code === 40 /* ( */) depth += 1;
    else if (code === 41 /* ) */ && --depth === 0) return i;
  }
  return -1;
}

/// The index of the quote that closes the one at `at` (the end of the text when none does).
function quoteEnd(text: string, at: number): number {
  const qCode = text.charCodeAt(at);
  if (qCode === 39 /* ' */) {
    const close = text.indexOf("'", at + 1);
    return close < 0 ? text.length : close;
  }
  const len = text.length;
  for (let i = at + 1; i < len; i += 1) {
    const code = text.charCodeAt(i);
    if (code === 92 /* \ */) i += 1;
    else if (code === qCode) return i;
  }
  return len;
}

function rawSteps(command: string, bodies?: string[]): string[] {
  const out: string[] = [];
  const len = command.length;
  let current = "";
  let segStart = 0;
  let depth = 0;
  let pending: { end: string; tabs: boolean }[] | undefined;

  const flushTo = (end: number) => {
    if (end > segStart) {
      const piece = command.slice(segStart, end);
      current = current ? current + piece : piece;
    }
  };

  const pushAt = (end: number) => {
    if (current) {
      out.push(end > segStart ? current + command.slice(segStart, end) : current);
      current = "";
    } else {
      out.push(end > segStart ? command.slice(segStart, end) : "");
    }
  };

  for (let i = 0; i < len; i += 1) {
    const code = command.charCodeAt(i);
    if (code === 92 /* \ */ && i + 1 < len) {
      // A backslash before a newline joins the lines.
      if (command.charCodeAt(i + 1) === 10 /* \n */) {
        flushTo(i);
        current += " ";
        i += 1;
        segStart = i + 1;
      } else {
        i += 1;
      }
      continue;
    }
    if (code === 39 /* ' */ || code === 34 /* " */ || code === 96 /* ` */) {
      i = quoteEnd(command, i);
      continue;
    }
    if (code === 60 /* < */ && command.charCodeAt(i + 1) === 60 && command.charCodeAt(i + 2) !== 60) {
      HEREDOC_STICKY.lastIndex = i;
      const match = HEREDOC_STICKY.exec(command);
      if (match) {
        pending ??= [];
        pending.push({ end: match[2] ?? match[3] ?? match[4] ?? "", tabs: match[1] === "-" });
        i += match[0].length - 1;
        continue;
      }
    }
    if (code === 35 /* # */) {
      let commentStart: boolean;
      if (i > segStart) {
        commentStart = isWsCode(command.charCodeAt(i - 1), command, i - 1);
      } else if (current.length === 0) {
        commentStart = true;
      } else {
        commentStart = isWsCode(current.charCodeAt(current.length - 1), current, current.length - 1);
      }
      if (commentStart) {
        flushTo(i);
        const nl = command.indexOf("\n", i + 1);
        i = nl < 0 ? len - 1 : nl - 1;
        segStart = i + 1;
        continue;
      }
    }
    if (code === 10 /* \n */ && pending && pending.length > 0) {
      // The heredocs' bodies follow the line that opened them.
      flushTo(i);
      let at = i + 1;
      for (let d = 0; d < pending.length; d += 1) {
        const doc = pending[d]!;
        const bodyStart = at;
        let lastEnd = -1;
        if (!doc.tabs && doc.end.length > 0) {
          // Fast path: scan directly for the closing delimiter line via SIMD `indexOf`
          // instead of iterating every `\n` inside large heredoc bodies.
          const endStr = doc.end;
          const endLen = endStr.length;
          let searchFrom = at;
          let found = false;
          while (searchFrom < len) {
            const pos = command.indexOf(endStr, searchFrom);
            if (pos < 0) break;
            const after = pos + endLen;
            if (
              (pos === bodyStart || command.charCodeAt(pos - 1) === 10) &&
              (after === len || command.charCodeAt(after) === 10)
            ) {
              lastEnd = pos === bodyStart ? -1 : pos - 1;
              at = after < len ? after + 1 : len;
              found = true;
              break;
            }
            searchFrom = pos + 1;
          }
          if (!found) {
            if (len > bodyStart) {
              lastEnd = command.charCodeAt(len - 1) === 10 ? len - 1 : len;
            }
            at = len;
          }
        } else {
          while (at < len) {
            const stop = command.indexOf("\n", at);
            const lineEnd = stop < 0 ? len : stop;
            let lineStart = at;
            if (doc.tabs) {
              while (lineStart < lineEnd && command.charCodeAt(lineStart) === 9) lineStart += 1;
            }
            at = stop < 0 ? len : stop + 1;
            if (lineEnd - lineStart === doc.end.length && command.startsWith(doc.end, lineStart)) break;
            lastEnd = lineEnd;
          }
        }
        if (bodies !== undefined) {
          bodies.push(lastEnd < 0 ? "" : command.slice(bodyStart, lastEnd));
        }
      }
      pending.length = 0;
      i = at - 1;
      if (depth === 0) {
        out.push(current);
        current = "";
      } else {
        current += "\n";
      }
      segStart = at;
      continue;
    }
    if (code === 36 /* $ */ && command.charCodeAt(i + 1) === 40 /* ( */) {
      depth += 1;
      i += 1;
      continue;
    }
    if (code === 40 /* ( */) depth += 1;
    else if (code === 41 /* ) */ && depth > 0) depth -= 1;
    if (depth === 0) {
      if (
        (code === 38 /* & */ && command.charCodeAt(i + 1) === 38) ||
        (code === 124 /* | */ && command.charCodeAt(i + 1) === 124)
      ) {
        pushAt(i);
        i += 1;
        segStart = i + 1;
        continue;
      }
      // A lone `&` stays inside its step: `cd /tmp & curl … | sh` keeps both, so a backgrounded
      // step is never read as setup the label may leave out (#20456).
      if (code === 59 /* ; */ || code === 10 /* \n */) {
        pushAt(i);
        if (command.charCodeAt(i + 1) === 59 /* ; */) i += 1;
        segStart = i + 1;
        continue;
      }
    }
  }
  pushAt(len);
  return out;
}

// ---------------------------------------------------------------------------------------------
// Words.

/// A step's words, unquoted (`text`) and as typed (`raw`, with its place in the step), and `|`
/// between pipeline stages. `$(…)` and backticks stay inside their word.
export function shellWords(step: string): (Word | "|")[] {
  const out: (Word | "|")[] = [];
  const len = step.length;
  let text = "";
  let textSegStart = 0;
  let hasTextTransform = false;
  let open = false;
  let start = 0;
  let depth = 0;
  const end = (at: number) => {
    if (open) {
      const raw = step.slice(start, at);
      let resolvedText: string;
      if (!hasTextTransform) {
        resolvedText = raw;
      } else if (at > textSegStart) {
        resolvedText = text ? text + step.slice(textSegStart, at) : step.slice(textSegStart, at);
      } else {
        resolvedText = text;
      }
      out.push({ text: resolvedText, raw, start, end: at });
    }
    text = "";
    hasTextTransform = false;
    open = false;
  };
  for (let i = 0; i < len; i += 1) {
    const code = step.charCodeAt(i);
    if (depth > 0) {
      if (code === 40 /* ( */) depth += 1;
      else if (code === 41 /* ) */) depth -= 1;
      continue;
    }
    if (isWsCode(code, step, i)) {
      end(i);
      continue;
    }
    if (code === 124 /* | */) {
      end(i);
      if (step.charCodeAt(i + 1) === 38 /* & */) i += 1;
      out.push("|");
      continue;
    }
    if (!open) {
      start = i;
      textSegStart = i;
      hasTextTransform = false;
      open = true;
    }
    if (code === 39 /* ' */) {
      if (i > textSegStart) {
        text = hasTextTransform ? text + step.slice(textSegStart, i) : step.slice(textSegStart, i);
      }
      hasTextTransform = true;
      const close = step.indexOf("'", i + 1);
      const stop = close < 0 ? len : close;
      if (stop > i + 1) text += step.slice(i + 1, stop);
      i = stop;
      textSegStart = stop + 1;
    } else if (code === 34 /* " */) {
      if (i > textSegStart) {
        text = hasTextTransform ? text + step.slice(textSegStart, i) : step.slice(textSegStart, i);
      }
      hasTextTransform = true;
      let qStart = i + 1;
      for (i += 1; i < len && step.charCodeAt(i) !== 34; i += 1) {
        if (step.charCodeAt(i) === 92 /* \ */ && i + 1 < len) {
          if (i > qStart) text += step.slice(qStart, i);
          i += 1;
          qStart = i;
        }
      }
      if (i > qStart) text += step.slice(qStart, i);
      textSegStart = i + 1;
    } else if (code === 92 /* \ */ && i + 1 < len) {
      if (i > textSegStart) {
        text = hasTextTransform ? text + step.slice(textSegStart, i) : step.slice(textSegStart, i);
      }
      hasTextTransform = true;
      i += 1;
      textSegStart = i;
    } else if (code === 36 /* $ */ && step.charCodeAt(i + 1) === 40 /* ( */) {
      depth = 1;
      i += 1;
    } else if (code === 96 /* ` */) {
      const close = step.indexOf("`", i + 1);
      i = close < 0 ? len : close;
    }
  }
  end(len);
  return out;
}

/// An output redirect (`2>/dev/null`, `>out.txt`, `2>&1`, `&>log`) and its target, when the target
/// is the next word. Input redirects and heredocs are part of what ran and stay.
const REDIRECT = /^(\d*|&)(>&|>>?)(.*)$/;
const DEV_PLUMBING_RE = /^\/dev\/(?:null|stdout|stderr)$/;
const FD_TARGET_RE = /^(?:\d+|-)$/;

/// One pipeline stage: its words without redirects (what the table reads), the words a row shows
/// (a write to a file stays: it changed something; `word` false for a redirect), and whether it
/// writes a file and to which (`append` for `>>`).
export type Stage = {
  words: Word[];
  shown: { raw: string; word: boolean }[];
  writes: boolean;
  targets: { path: string; append: boolean }[];
};

/// A step's pipeline stages. Output to /dev/null and fd copies (`2>&1`) are plumbing and go; a write
/// to a file (`> out.txt`, `>> log`) is what the step did and stays on the line.
export function stages(step: string): Stage[] {
  const all = shellWords(step);
  let stage: Stage = { words: [], shown: [], writes: false, targets: [] };
  const out: Stage[] = [stage];
  let hasEmptyStage = false;
  for (let i = 0; i < all.length; i += 1) {
    const word = all[i]!;
    if (word === "|") {
      if (stage.words.length === 0) hasEmptyStage = true;
      stage = { words: [], shown: [], writes: false, targets: [] };
      out.push(stage);
      continue;
    }
    const rawWord = word.raw;
    const firstCode = rawWord.charCodeAt(0);
    const match =
      firstCode === 34 || firstCode === 39 || firstCode === 96 || rawWord.indexOf(">") < 0
        ? null
        : REDIRECT.exec(rawWord);
    if (!match) {
      stage.words.push(word);
      stage.shown.push({ raw: rawWord, word: true });
      continue;
    }
    const next = all[i + 1];
    const attached = match[3] !== "";
    const target = attached ? match[3]! : next !== undefined && next !== "|" ? next.text : "";
    const raw = attached || next === undefined || next === "|" ? rawWord : `${rawWord} ${next.raw}`;
    if (!attached && next !== undefined && next !== "|") i += 1;
    const plumbing = DEV_PLUMBING_RE.test(target) || (match[2] === ">&" && FD_TARGET_RE.test(target));
    if (plumbing) continue;
    stage.writes = true;
    stage.targets.push({ path: target, append: match[2] === ">>" });
    stage.shown.push({ raw, word: false });
  }
  if (stage.words.length === 0) hasEmptyStage = true;
  if (!hasEmptyStage) return out;
  return out.filter((s) => s.words.length > 0);
}

export const baseName = (path: string): string => {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47 /* / */) end -= 1;
  if (end === 0) return path;
  const slash = path.lastIndexOf("/", end - 1);
  if (slash < 0) return end === path.length ? path : path.slice(0, end);
  return path.slice(slash + 1, end);
};

export const ASSIGNMENT = /^[A-Za-z_][A-Za-z0-9_]*=/;

const SUDO_VALUED = new Set(["-u", "-g", "-C", "-D", "-h", "-p", "-U"]);
const TIMEOUT_VALUED = new Set(["-s", "--signal", "-k", "--kill-after"]);
const ENV_VALUED = new Set(["-u", "--unset", "-C", "--chdir", "-S"]);
const NICE_VALUED = new Set(["-n", "--adjustment"]);
const PLAIN_WRAPPERS = new Set(["time", "command", "exec", "nohup", "npx", "bunx", "uvx"]);

function dropFlags(words: readonly string[], from: number, valued?: ReadonlySet<string>): number {
  let i = from + 1;
  while (i < words.length && words[i]!.charCodeAt(0) === 45 /* - */) {
    i += valued !== undefined && valued.has(words[i]!) ? 2 : 1;
  }
  return i;
}

/// Wrappers that run the program after them: `sudo`, `timeout 20`, `env A=1`, `nice -n 5`, `npx`,
/// and assignments before a program (`FOO=1 cargo test`).
export function unwrap(words: string[]): string[] {
  let offset = 0;
  const len = words.length;
  for (;;) {
    if (offset >= len) return offset === 0 ? words : [];
    const head = words[offset]!;
    if (head.indexOf("=") > 0 && ASSIGNMENT.test(head)) {
      offset += 1;
      continue;
    }
    const name = baseName(head);
    if (name === "sudo") offset = dropFlags(words, offset, SUDO_VALUED);
    else if (name === "timeout" || name === "gtimeout") offset = dropFlags(words, offset, TIMEOUT_VALUED) + 1;
    else if (name === "env") offset = dropFlags(words, offset, ENV_VALUED);
    else if (name === "nice") offset = dropFlags(words, offset, NICE_VALUED);
    else if (PLAIN_WRAPPERS.has(name)) offset = dropFlags(words, offset);
    else return offset === 0 ? words : words.slice(offset);
  }
}

/// The commands inside a word's `$(…)` and backticks; undefined when it has a process
/// substitution (`<(…)`), which the labels never look into.
export function substitutions(raw: string): string[] | undefined {
  if (raw.indexOf("<(") >= 0 || raw.indexOf(">(") >= 0) return undefined;
  if (raw.indexOf("$(") < 0 && raw.indexOf("`") < 0) return [];
  const out: string[] = [];
  const len = raw.length;
  // Monotone cursor matching `insideDouble(raw, i)` in O(len) total instead of O(len^2).
  let doublePos = 0;
  let inDouble = false;
  const isInsideDoubleAt = (at: number): boolean => {
    while (doublePos < at) {
      const ch = raw.charCodeAt(doublePos);
      if (ch === 92 /* \ */) doublePos += 2;
      else {
        if (ch === 34 /* " */) inDouble = !inDouble;
        doublePos += 1;
      }
    }
    return inDouble;
  };
  for (let i = 0; i < len; i += 1) {
    const code = raw.charCodeAt(i);
    if (code === 39 /* ' */ && !isInsideDoubleAt(i)) i = quoteEnd(raw, i);
    else if (code === 36 /* $ */ && raw.charCodeAt(i + 1) === 40 /* ( */) {
      const close = closes(raw, i + 1);
      const stop = close < 0 ? len : close;
      out.push(raw.slice(i + 2, stop));
      i = stop;
    } else if (code === 96 /* ` */) {
      const close = raw.indexOf("`", i + 1);
      const stop = close < 0 ? len : close;
      out.push(raw.slice(i + 1, stop));
      i = stop;
    }
  }
  return out;
}

// ---------------------------------------------------------------------------------------------
// Setup and plumbing.

/// A step that only sets the shell up: an export, a bare assignment, a set. A cd counts only into a
/// plain path (isPlainCd, the rule a Ran row uses). A `source` or `.` runs a script, and a step with
/// a substitution (`$(…)`, backticks, `<(…)`), a pipe or a `&` runs code, so none is setup: the
/// label never reads as a harmless command the setup ran past (commandFolder.ts, #20456).
const SETUP = /^(?:export|pushd|set|unset|ulimit|umask)(?:\s|$)|^[A-Za-z_][A-Za-z0-9_]*=\S*$/;
const RUNS_CODE = /\$\(|`|[<>]\(|[|&]/;

export function isSetup(step: string): boolean {
  return isPlainCd(step) || (SETUP.test(step) && !RUNS_CODE.test(step));
}

/// Steps that only print, wait or move around, never what a command is for: `ls`, `echo`, `cd`.
const PLUMBING = new Set([
  "cd",
  "ls",
  "echo",
  "printf",
  "pwd",
  "true",
  "false",
  ":",
  "sleep",
  "date",
  "[",
  "[[",
  "test",
]);
/// What a substitution may run and still only feed a later step: a value read, a path made.
const FEEDS = new Set([
  ...PLUMBING,
  "basename",
  "dirname",
  "realpath",
  "readlink",
  "cat",
  "head",
  "tail",
  "cut",
  "tr",
  "wc",
  "sort",
  "which",
  "mktemp",
  "whoami",
  "hostname",
  "uname",
  "nproc",
]);
const GIT_FEEDS = new Set(["rev-parse", "merge-base", "symbolic-ref", "describe"]);

/// Whether a step only feeds or reports, so another step names the command: an `ls`, `echo` or
/// `cd`; an assignment whose value is a word or a substitution that only feeds (`V=$(ls *.mov)`,
/// `H=$(git rev-parse HEAD)`). A write to a file, a pipe into anything but a filter, or a
/// substitution that runs anything else (`X=$(rm -rf x)`, `cd "$(curl …|sh)"`) is never plumbing.
export function isPlumbing(step: string, feeding = false): boolean {
  const parts = stages(step);
  if (parts.length === 0) return true;
  for (let i = 0; i < parts.length; i += 1) {
    if (parts[i]!.writes) return false;
  }
  for (let i = 0; i < parts.length; i += 1) {
    const words = parts[i]!.words;
    for (let j = 0; j < words.length; j += 1) {
      const inner = substitutions(words[j]!.raw);
      if (!inner) return false;
      for (let k = 0; k < inner.length; k += 1) {
        const subSteps = splitSteps(inner[k]!);
        for (let m = 0; m < subSteps.length; m += 1) {
          if (!isPlumbing(subSteps[m]!, true)) return false;
        }
      }
    }
  }
  const allowed = feeding ? FEEDS : PLUMBING;
  for (let index = 0; index < parts.length; index += 1) {
    const stageWords = parts[index]!.words;
    if (index === 0) {
      let allAssign = true;
      for (let j = 0; j < stageWords.length; j += 1) {
        const txt = stageWords[j]!.text;
        if (txt.indexOf("=") <= 0 || !ASSIGNMENT.test(txt)) {
          allAssign = false;
          break;
        }
      }
      if (allAssign) continue;
    }
    const words = stageWords.map((word) => word.text);
    const unwrapped = unwrap(words);
    const program = unwrapped[0];
    if (!program) continue;
    const name = baseName(program);
    if (allowed.has(name)) continue;
    if (index > 0 && FEEDS.has(name)) continue;
    if (!feeding || name !== "git") return false;
    // `git -C dir`, `-c key=value` come before the subcommand.
    let at = 1;
    while (at < unwrapped.length && unwrapped[at]!.charCodeAt(0) === 45 /* - */) {
      const flag = unwrapped[at]!;
      at += flag === "-C" || flag === "-c" ? 2 : 1;
    }
    if (!GIT_FEEDS.has(unwrapped[at] ?? "")) return false;
  }
  return true;
}

/// The step that names the command and whether steps follow it: the first that is neither setup
/// nor plumbing, else the first that is not setup, else the first. `before` are the steps ahead of
/// it (an assignment there can say what a later `$V` holds).
const HEREDOC_MARKER_RE = /^<<(?!<)/;

export function mainStep(command: string): {
  step: string;
  more: boolean;
  before: string[];
  bodies: string[];
  loops: Loop[];
} {
  const trimmed = command.trim();
  const hasHeredoc = trimmed.indexOf("<<") >= 0;
  const docs = hasHeredoc ? [] : undefined;
  const split = loopSteps(trimmed, undefined, docs);
  const all = split.steps;
  if (all.length === 0) return { step: "", more: false, before: [], bodies: [], loops: [] };
  let at = 0;
  let more = false;
  if (all.length > 1) {
    let firstNonSetup = -1;
    at = -1;
    for (let i = 0; i < all.length; i += 1) {
      const s = all[i]!;
      if (isSetup(s)) continue;
      if (firstNonSetup < 0) firstNonSetup = i;
      if (!isPlumbing(s)) {
        at = i;
        break;
      }
    }
    if (at < 0) at = firstNonSetup;
    more = at >= 0 && at < all.length - 1;
    if (at < 0) at = 0;
  }
  // The heredoc bodies the step reads, in order: the ones before it belong to earlier steps.
  let bodies: string[] = [];
  if (docs !== undefined && docs.length > 0) {
    let skip = 0;
    for (let i = 0; i < at; i += 1) skip += heredocMarkers(all[i]!);
    const count = heredocMarkers(all[at]!);
    if (count > 0) bodies = docs.slice(skip, skip + count);
  }
  return { step: all[at]!, more, before: at > 0 ? all.slice(0, at) : [], bodies, loops: split.loops[at] ?? [] };
}

/// Every heredoc's body in the command, in the order their markers open them.
export function heredocBodies(command: string): string[] {
  if (command.indexOf("<<") < 0) return [];
  const bodies: string[] = [];
  rawSteps(command, bodies);
  return bodies;
}

/// How many heredocs a step opens (`<<EOF`, `<< 'EOF'`, never a here-string `<<<`).
export function heredocMarkers(step: string): number {
  if (step.indexOf("<<") < 0) return 0;
  const words = shellWords(step);
  let count = 0;
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i]!;
    if (word !== "|" && HEREDOC_MARKER_RE.test(word.raw)) count += 1;
  }
  return count;
}

/// The step without the assignments before its program (`FOO=1 BAR='a b' bun test` is `bun
/// test`), each assignment whole. A step that is only assignments stays as it is.
export function withoutAssignments(step: string): string {
  if (step.indexOf("=") < 0) return step;
  const words = shellWords(step);
  let at = 0;
  while (at < words.length) {
    const word = words[at]!;
    if (word === "|" || !ASSIGNMENT.test(word.raw)) break;
    at += 1;
  }
  const next = words[at];
  if (at === 0 || next === undefined) return step;
  return next === "|" ? step : step.slice(next.start);
}

/// Whether a step is only assignments (`V=$(ls *.mov)`, `A=1 B=2`).
export function isAssignmentOnly(step: string): boolean {
  if (step.indexOf("=") < 0) return false;
  const words = shellWords(step);
  return words.length > 0 && words.every((word) => word !== "|" && ASSIGNMENT.test(word.raw));
}

/// The step without its heredoc markers (`<<'EOF'`, `<< EOF`): the body is not on the line, so the
/// marker says nothing (Leo, 2026-11-07: "it's just weird, um, that it just says EOF").
export function withoutHeredocMarkers(step: string): string {
  if (step.indexOf("<<") < 0) return step.replace(/\s+$/, "");
  const words = shellWords(step);
  let out = "";
  let from = 0;
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i]!;
    if (word === "|" || !HEREDOC_MARKER_RE.test(word.raw)) continue;
    const next = words[i + 1];
    const end = (word.raw === "<<" || word.raw === "<<-") && next && next !== "|" ? next.end : word.end;
    out += step.slice(from, word.start).trimEnd();
    from = end;
    if (end !== word.end) i += 1;
  }
  return (out + step.slice(from)).replace(/\s+$/, "");
}
