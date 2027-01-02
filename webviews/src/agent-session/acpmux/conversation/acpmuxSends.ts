// A shell call that only sends another agent a message with `acpmux send` (or `cmux acp send`).
// Its target and text are read from the command line, so the pane shows "Sending message to
// <target>" or "Sent message to <target>" instead of the raw command.
//
// The line is parsed as a shell would (`shellCommands`). Wrappers that run a given command are
// looked through: `reach HOST '…'` and `ssh [OPTIONS] [USER@]HOST '…'` (target lives on HOST),
// `bash -c`, `timeout N`, `env X=Y`, `perl -e 'alarm N; exec @ARGV'`, `nohup`, `nice`, `command`,
// `exec`. Only a command in command position counts: `echo "acpmux send x y"` prints words.
// A line that also does other work (`git push && acpmux send …`) stays a command row. `cd`,
// `export`, echo and filters that read no file (`| tail -1`) are not work. A file-writing
// redirect is work, and so is a command substitution unless it only reads (`"$(cat note.md)"`).
//
// Options follow `acpmux send --help`; `--status ID` and `--help` send nothing. The text is
// unknown when the prompt is stdin not in the line (`-`, or none) or holds an expansion: the row
// then names only the target. The target is the word given (`name`, `host/name`, `host:name`,
// `reports:person`), with no session-name list.
import type { AcpmuxActivity } from "../model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type AcpmuxSend = {
  /// The session the message went to, as named; `host/name` when run through `reach HOST` with no
  /// host of its own.
  target: string;
  /// The message, when the command line holds it.
  text?: string;
  /// The file the message is read from when the line lacks its words (`"$(cat note.md)"`,
  /// `"$(<note.md)"`, `- < note.md`); the row shows it instead of the text.
  file?: string;
  /// `--no-wait`: it printed how the daemon took it (`queued`, `steered`), not the reply.
  noWait: boolean;
  /// Count of other commands doing work (`git push && acpmux send …`, a file-writing redirect): the
  /// row says "and N more".
  others?: number;
  /// The call's exit status is the send's: last command, output piped nowhere, no earlier `||` that
  /// could skip it. Otherwise (`… | tail -1`, `… && make`) another command's.
  ownsExit?: true;
  /// Unknown whether the send ran: an earlier `&&` or `||` may have skipped it.
  unsure?: true;
};

/// What acpmux prints on a failed send: the text line (`acpmux: no_session: …`) or, with
/// `--json`, its error object.
const SEND_ERROR = /^acpmux: [a-z_]+: |"error"\s*:\s*\{\s*"code"/m;

/// What acpmux prints when a `--no-wait` send went: `queued`, `steered` or `delivered`, as a
/// line or JSON field.
const SEND_TAKEN = /^(?:queued|steered|delivered)\b|"(?:queued|steered|delivered)"\s*:\s*true/m;

/// Whether the send failed: by exit status when it is the send's, else by acpmux's error line; a
/// failed background run counts either way.
export function sendFailed(send: AcpmuxSend, status: { failed: boolean; output?: string }): boolean {
  if (send.ownsExit) return status.failed;
  return SEND_ERROR.test(status.output ?? "");
}

/// A send's row state; `ended` when the call ended but neither status nor output says whether
/// the message went (`git push && acpmux send …; git status`).
export type SendState = "sending" | "sent" | "failed" | "ended";

export type AcpmuxSendCall = AcpmuxSend & { state: SendState };

/// The send a shell call makes, with its state, or nil for other calls.
export function acpmuxSendCall(tool: Tool, priorFiles?: ReadonlyMap<string, string>): AcpmuxSendCall | undefined {
  if (tool.kind !== "execute" || !tool.command) return undefined;
  return acpmuxSendCallWithParsed(tool, priorFiles);
}

function acpmuxSendCallWithParsed(
  tool: Tool,
  priorFiles?: ReadonlyMap<string, string>,
  parsedCommands?: readonly ShellCommand[],
): AcpmuxSendCall | undefined {
  const command = tool.command!;
  const send = readAcpmuxSend(
    command,
    undefined,
    0,
    priorFiles,
    undefined,
    undefined,
    { sends: 0, opaque: false },
    parsedCommands,
  );
  if (!send) return undefined;
  // A backgrounded send runs and ends there (model.ts `background`).
  const background = tool.background?.state;
  // Failed by status (toolGroups.ts `isFailed`) or its background run, even while the starting call
  // still reads as running.
  const failed =
    sendFailed(send, {
      failed: tool.status === "failed" || (tool.exitCode !== undefined && tool.exitCode !== 0),
      output: tool.output,
    }) ||
    (send.ownsExit === true && (background === "failed" || background === "stopped"));
  const running = tool.status === "pending" || tool.status === "in_progress" || background === "running";
  // A possibly skipped send went if its status is its own or acpmux said it took it.
  const went = send.ownsExit || !send.unsure || (send.noWait && SEND_TAKEN.test(tool.output ?? ""));
  const state = failed ? "failed" : running ? "sending" : went ? "sent" : "ended";
  return { ...send, state };
}

/// One shell word: its text after quote removal, and whether that text is fixed (no expansion,
/// substitution or backtick).
export type ShellWord = { text: string; literal: boolean };

/// A simple command: its words, its stdin if given (here-document, here-string, or `file` for
/// `< path`), the operator after it (`;` for a line break, "" at the end), whether a redirect
/// writes a file (not `2>&1` or `>/dev/null`), and the scripts its substitutions run.
export type ShellCommand = {
  words: ShellWord[];
  stdin?: ShellWord | "file";
  stdinQuoted?: boolean;
  stdinUnsafe?: true;
  stdinRedirects?: number;
  /// Path of a file stdin redirect; resolved only if an earlier command in this recorded call
  /// wrote a literal here-document there.
  stdinFile?: ShellWord;
  op: "" | ";" | "&&" | "||" | "|" | "&";
  writes?: true;
  /// Count of output/path redirects (`2>` counts).
  redirectWrites?: number;
  /// Redirects too ambiguous for recorded message provenance (append, fd duplication, non-stdout,
  /// dynamic path, second output target).
  redirectUnsafe?: true;
  grouped?: true;
  /// A literal path this command writes; never read from disk.
  writeFile?: ShellWord;
  /// Its stdout goes elsewhere than the next command (`> out`, `>/dev/null`; not `2>&1`).
  stdout?: true;
  runs?: string[];
};

type Pending = Partial<Pick<ShellCommand, "stdin" | "runs">>;

// ASCII lookup table for zero-regex character classification in the POSIX lexer.
const F_META = 1; // [ \t\r\n;&|()<>]
const F_COMMENT_PREV = 2; // [\s;&|()] in ASCII
const F_WORD_STOP = 4; // F_META | ['"\\$`*?[\]{}]
const CHAR_FLAGS = new Uint8Array(128);
for (const code of [32, 9, 13, 10, 59, 38, 124, 40, 41, 60, 62]) CHAR_FLAGS[code]! |= F_META | F_WORD_STOP;
for (const code of [9, 10, 11, 12, 13, 32, 59, 38, 124, 40, 41]) CHAR_FLAGS[code]! |= F_COMMENT_PREV;
for (const code of [39, 34, 92, 36, 96, 42, 63, 91, 123, 125]) CHAR_FLAGS[code]! |= F_WORD_STOP;

const NON_ASCII_COMMENT_PREV = /[\s;&|()]/;

function isCommentPrev(line: string, prevIndex: number): boolean {
  const c = line.charCodeAt(prevIndex);
  if (c < 128) return (CHAR_FLAGS[c]! & F_COMMENT_PREV) !== 0;
  return NON_ASCII_COMMENT_PREV.test(line[prevIndex]!);
}

function isDigitsOrDash(text: string): boolean {
  const len = text.length;
  if (len === 0) return false;
  if (len === 1 && text.charCodeAt(0) === 45) return true;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

function hasQuoteOrBackslash(line: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const c = line.charCodeAt(i);
    if (c === 39 || c === 34 || c === 92) return true;
  }
  return false;
}

type ParsedRedirect = { op: string; fd: string | undefined; end: number };

/// Zero-alloc equivalent of `/^(?:\d*(?:<<<|<<-|<<|>>|>&|<&|>\||<>|>|<)|&>>|&>)/` over up to 8 chars at `index`.
function matchRedirectAt(line: string, index: number, len: number): ParsedRedirect | undefined {
  const first = line.charCodeAt(index);
  if (first === 38) {
    // `&>` or `&>>`
    if (index + 1 < len && line.charCodeAt(index + 1) === 62) {
      if (index + 2 < len && line.charCodeAt(index + 2) === 62) {
        return { op: "&>>", fd: undefined, end: index + 3 };
      }
      return { op: "&>", fd: undefined, end: index + 2 };
    }
    return undefined;
  }
  let p = index;
  const maxEnd = Math.min(len, index + 8);
  while (p < maxEnd) {
    const d = line.charCodeAt(p);
    if (d < 48 || d > 57) break;
    p += 1;
  }
  if (p >= maxEnd) return undefined;
  const c1 = line.charCodeAt(p);
  if (c1 !== 60 && c1 !== 62) return undefined;
  const fd = p > index ? line.slice(index, p) : undefined;
  const c2 = p + 1 < maxEnd ? line.charCodeAt(p + 1) : 0;
  if (c1 === 60) {
    if (c2 === 60) {
      const c3 = p + 2 < maxEnd ? line.charCodeAt(p + 2) : 0;
      if (c3 === 60) return { op: "<<<", fd, end: p + 3 };
      if (c3 === 45) return { op: "<<-", fd, end: p + 3 };
      return { op: "<<", fd, end: p + 2 };
    }
    if (c2 === 38) return { op: "<&", fd, end: p + 2 };
    if (c2 === 62) return { op: "<>", fd, end: p + 2 };
    return { op: "<", fd, end: p + 1 };
  }
  if (c2 === 62) return { op: ">>", fd, end: p + 2 };
  if (c2 === 38) return { op: ">&", fd, end: p + 2 };
  if (c2 === 124) return { op: ">|", fd, end: p + 2 };
  return { op: ">", fd, end: p + 1 };
}

/// A line's simple commands in order, split and quoted as POSIX shell does. Lenient: an unclosed
/// quote or substitution runs to the end.
export function shellCommands(line: string): ShellCommand[] {
  const len = line.length;
  const commands: ShellCommand[] = [];
  let words: ShellWord[] = [];
  let stdin: ShellCommand["stdin"];
  let stdinQuoted = false;
  let stdinUnsafe = false;
  let stdinRedirects = 0;
  let stdinFile: ShellCommand["stdinFile"];
  let writes = false;
  let redirectWrites = 0;
  let redirectUnsafe = false;
  let grouped = false;
  let writeFile: ShellCommand["writeFile"];
  let stdout = false;
  let runs: string[] = [];
  /// Here-documents opened on the current line, read once it ends; `stdin` false when a later
  /// redirect (`<<EOF < file`) took stdin.
  let pending: { delimiter: string; strip: boolean; quoted: boolean; stdin: boolean; command: Pending }[] = [];
  /// Here-documents the current command opened; their bodies land on it after the line.
  let docs: (typeof pending)[number][] = [];
  let index = 0;
  /// A `)` just closed a group: the operator after it belongs to its last command.
  let closed = false;
  const end = (op: ShellCommand["op"]) => {
    const empty = !(words.length || stdin || writes || runs.length || docs.length);
    if (empty && closed && op !== ";" && commands.length) commands[commands.length - 1]!.op = op;
    closed = false;
    if (!empty) {
      const command: ShellCommand = {
        words,
        op,
        ...(stdin && { stdin }),
        ...(stdinQuoted && { stdinQuoted: true as const }),
        ...(stdinUnsafe && { stdinUnsafe: true as const }),
        ...(stdinRedirects && { stdinRedirects }),
        ...(stdinFile && { stdinFile }),
        ...(writes && { writes: true as const }),
        ...(redirectWrites && { redirectWrites }),
        ...(redirectUnsafe && { redirectUnsafe: true as const }),
        ...(writeFile && { writeFile }),
        ...(stdout && { stdout: true as const }),
        ...(runs.length && { runs }),
      };
      commands.push(command);
      // The here-document body is read after the line and fills this command's stdin.
      for (const doc of docs) doc.command = command;
    }
    words = [];
    stdin = undefined;
    stdinQuoted = false;
    stdinUnsafe = false;
    stdinRedirects = 0;
    stdinFile = undefined;
    writes = false;
    redirectWrites = 0;
    redirectUnsafe = false;
    writeFile = undefined;
    stdout = false;
    runs = [];
    docs = [];
  };
  const readBodies = () => {
    if (pending.length === 0) return;
    for (const doc of pending) {
      const delim = doc.delimiter;
      const dLen = delim.length;
      let body: string;
      if (!doc.strip) {
        const bodyStart = index;
        let bodyEnd = index;
        let hasLines = false;
        while (index < len) {
          const stop = line.indexOf("\n", index);
          const lineEnd = stop < 0 ? len : stop;
          if (lineEnd - index === dLen && line.startsWith(delim, index)) {
            index = stop < 0 ? len : stop + 1;
            break;
          }
          hasLines = true;
          bodyEnd = lineEnd;
          index = stop < 0 ? len : stop + 1;
        }
        body = !hasLines
          ? ""
          : bodyEnd < len && line.charCodeAt(bodyEnd) === 10
            ? line.slice(bodyStart, bodyEnd + 1)
            : `${line.slice(bodyStart, bodyEnd)}\n`;
      } else {
        const lines: string[] = [];
        while (index < len) {
          const stop = line.indexOf("\n", index);
          const lineEnd = stop < 0 ? len : stop;
          let trimmedStart = index;
          while (trimmedStart < lineEnd && line.charCodeAt(trimmedStart) === 9) trimmedStart += 1;
          index = stop < 0 ? len : stop + 1;
          if (lineEnd - trimmedStart === dLen && line.startsWith(delim, trimmedStart)) break;
          lines.push(line.slice(trimmedStart, lineEnd));
        }
        body = lines.length ? `${lines.join("\n")}\n` : "";
      }
      if (doc.stdin) {
        doc.command.stdin = {
          text: body,
          literal: doc.quoted || (body.indexOf("$") < 0 && body.indexOf("`") < 0 && body.indexOf("\\") < 0),
        };
      }
      if (!doc.quoted) {
        const found = substitutions(body);
        if (found.length) doc.command.runs = [...(doc.command.runs ?? []), ...found];
      }
    }
    pending = [];
  };
  while (index < len) {
    const code = line.charCodeAt(index);
    if (code === 92 && index + 1 < len && line.charCodeAt(index + 1) === 10) {
      index += 2;
      continue;
    }
    if (code === 32 || code === 9 || code === 13) {
      index += 1;
      continue;
    }
    if (code === 35 && (index === 0 || isCommentPrev(line, index - 1))) {
      const nl = line.indexOf("\n", index + 1);
      index = nl < 0 ? len : nl;
      continue;
    }
    if (code === 10) {
      index += 1;
      end(";");
      readBodies();
      continue;
    }
    if (code === 60 || code === 62 || code === 38 || (code >= 48 && code <= 57)) {
      const redirect = matchRedirectAt(line, index, len);
      if (redirect) {
        const { op, fd } = redirect;
        index = redirect.end;
        while (index < len) {
          const ws = line.charCodeAt(index);
          if (ws !== 32 && ws !== 9) break;
          index += 1;
        }
        const start = index;
        const [target, next] = readWord(line, index, runs);
        index = next;
        // Stdout leaves the pipe (`> f`, `&> f`, `>&f`, `1> f`); `2> f` keeps output on the terminal and
        // is not a message body source.
        const opFirst = op.charCodeAt(0);
        const isOutOp = opFirst === 62 || (opFirst === 38 && op.charCodeAt(1) === 62);
        if (opFirst === 60) {
          stdinRedirects += 1;
        }
        if (WRITES.has(op) || op === ">&" || op === "<&") {
          redirectWrites += 1;
          if (
            op !== ">" ||
            (fd !== undefined && fd !== "1") ||
            !target.literal ||
            target.text === "/dev/null" ||
            redirectWrites > 1
          )
            redirectUnsafe = true;
        }
        // A later stdout redirect or fd duplication shadows an earlier candidate. Only one plain `>` to
        // a literal path stays publishable; append, combined, `>&` and dynamic redirects clear it.
        if ((fd === undefined || fd === "1") && isOutOp)
          writeFile = op === ">" && target.literal && target.text !== "/dev/null" ? target : undefined;
        if (redirectUnsafe) writeFile = undefined;
        if (op === ">&" ? !isDigitsOrDash(target.text) : WRITES.has(op) && target.text !== "/dev/null") {
          writes = true;
        }
        if (isOutOp && (fd === undefined || fd === "1") && target.text !== "1") stdout = true;
        // The last stdin redirect wins. A here-string (`<<<`, also starts with `<`) is handled below.
        const takesStdin =
          (fd === undefined || fd === "0") && (op === "<" || op === "<>" || op === "<<" || op === "<<-");
        if (takesStdin) {
          if ((stdin !== undefined && stdin !== "file") || stdinQuoted || docs.some((doc) => doc.stdin))
            stdinUnsafe = true;
          for (const doc of docs) doc.stdin = false;
          stdinFile = op === "<" || op === "<>" ? target : undefined;
        }
        if (op === "<<" || op === "<<-") {
          if (fd !== undefined && fd !== "0") {
            redirectUnsafe = true;
            stdinUnsafe = true;
          }
          const quoted = hasQuoteOrBackslash(line, start, next);
          const validDelimiter = target.literal;
          if (!validDelimiter) {
            redirectUnsafe = true;
            stdinUnsafe = true;
          }
          const doc = {
            delimiter: target.text,
            strip: op === "<<-",
            quoted: validDelimiter && quoted,
            stdin: validDelimiter && (fd === undefined || fd === "0"),
            command: {},
          };
          pending.push(doc);
          docs.push(doc);
          stdin = undefined;
          stdinFile = undefined;
          // A non-zero fd's heredoc is not stdin; leave no quoted metadata for stdinOf or a pipe.
          stdinQuoted = validDelimiter && (fd === undefined || fd === "0") ? quoted : false;
        } else if (op === "<<<") {
          if (fd !== undefined || stdinQuoted || stdinFile !== undefined || docs.some((doc) => doc.stdin))
            stdinUnsafe = true;
          for (const doc of docs) doc.stdin = false;
          if (fd === undefined || fd === "0") stdin = { text: `${target.text}\n`, literal: target.literal };
          else redirectUnsafe = true;
        } else if (op === "<" || op === "<>") {
          stdin = "file";
        }
        // An fd 0 output redirect replaces any earlier heredoc/file source; ordinary `> out` keeps stdin
        // (`cat <<EOF > out`).
        if (fd === "0" && isOutOp) {
          for (const doc of docs) doc.stdin = false;
          stdin = undefined;
          stdinFile = undefined;
          stdinQuoted = false;
          stdinUnsafe = true;
        }
        // fd duplication can close or replace fd 0 (`0<&-`, `0<&3`): not a body source, and it shadows
        // an earlier heredoc/file.
        if (op === "<&" && (fd === undefined || fd === "0")) {
          for (const doc of docs) doc.stdin = false;
          stdin = undefined;
          stdinFile = undefined;
          stdinQuoted = false;
          stdinUnsafe = true;
        }
        continue;
      }
    }
    if (code === 59 || code === 38 || code === 124 || code === 40 || code === 41) {
      // Only syntax the lexer reaches counts; quotes, substitutions, comments and heredoc bodies are
      // consumed elsewhere and may hold these characters as text.
      if (code === 40 || code === 41) grouped = true;
      const nextCode = index + 1 < len ? line.charCodeAt(index + 1) : 0;
      if (code === 38 && nextCode === 38) {
        index += 2;
        end("&&");
      } else if (code === 124 && nextCode === 124) {
        index += 2;
        end("||");
      } else if (code === 59 && nextCode === 59) {
        index += 2;
        end(";");
      } else if (code === 124 && nextCode === 38) {
        index += 2;
        end("|");
      } else {
        index += 1;
        end(code === 124 ? "|" : code === 38 ? "&" : ";");
        if (code === 41) closed = true;
      }
      continue;
    }
    const [word, next] = readWord(line, index, runs);
    // `{ …; }` groups commands; braces are not words.
    if (next - index === 1 && (code === 123 || code === 125)) {
      index = next;
      grouped = true;
      end(";");
      continue;
    }
    index = next;
    words.push(word);
  }
  end("");
  readBodies();
  // A group can close after its command was emitted; mark the whole line once.
  if (grouped) for (const command of commands) command.grouped = true;
  return commands;
}

/**
 * Bodies an earlier recorded shell call wrote to a literal path. Transcript-only: never reads the
 * host filesystem. `undefined` means an unrecorded overwrite, so callers must forget the path.
 */
export type RecordedMessageBodyChange = { path: string; text?: string } | { reset: true };
const MESSAGE_PATH_MUTATORS = new Set([
  "cd",
  "cp",
  "env",
  "install",
  "mv",
  "popd",
  "pushd",
  "rm",
  "sed",
  "tee",
  "truncate",
]);

function recordedMessageBodyChange(command: ShellCommand): RecordedMessageBodyChange | undefined {
  // `;` is the synthetic terminator of a standalone heredoc. Any other operator may skip the write
  // or change cwd before the send.
  if (command.op !== "" && command.op !== ";") return { reset: true };
  if (
    command.grouped ||
    command.runs?.length ||
    command.stdinUnsafe ||
    (command.stdinRedirects ?? 0) !== 1 ||
    command.redirectUnsafe ||
    (command.redirectWrites ?? 0) > 1
  )
    return { reset: true };
  const words = unwrapped(command.words);
  const name = program(words[0]);
  if (command.writeFile?.literal) {
    const path = command.writeFile.text;
    // Relative paths, dot segments and duplicate separators depend on cwd or normalization; leave
    // the body unresolved unless the path is unambiguous.
    if (!path.startsWith("/") || path.includes("//") || path.includes("/./") || path.includes("/../"))
      return { reset: true };
    const body = command.words.length === 1 && name === "cat" && command.stdinQuoted ? command.stdin : undefined;
    if (!body || typeof body === "string" || !body.literal) return { reset: true };
    return {
      path,
      text: body.text,
    };
  }
  if (command.writes || !name || MESSAGE_PATH_MUTATORS.has(name) || SHELLS.has(name) || REMOTES.has(name))
    return { reset: true };
  // Unknown commands may write via libraries, scripts or xargs; fail closed rather than keep an
  // older body.
  return { reset: true };
}

/// Sound pre-filter: a command can only name `acpmux send` / `cmux acp send` if it contains `acp`
/// and `send` (unless quotes or backslashes split `send`, e.g. `acpmux 's''e''n''d'`).
function mayContainSend(line: string): boolean {
  if (line.indexOf("acp") < 0) return false;
  if (line.indexOf("send") >= 0) return true;
  return line.indexOf("'") >= 0 || line.indexOf('"') >= 0 || line.indexOf("\\") >= 0;
}

export function recordedMessageBodyChanges(line: string): RecordedMessageBodyChange[] {
  // Fast path: the only non-reset outcomes are (1) a standalone `acpmux send` (must pass `mayContainSend`),
  // or (2) a standalone `cat` writing a quoted here-document (`<<`) via `>` to an absolute path (`/`).
  // Every other shell command fails closed to `[{ reset: true }]` without lexing.
  const maybeSend = mayContainSend(line);
  if (!maybeSend && (line.indexOf("<<") < 0 || line.indexOf(">") < 0 || line.indexOf("/") < 0)) {
    return [{ reset: true }];
  }
  const commands = shellCommands(line);
  // A control operator can skip a write or change cwd; with no event-level execution record, drop
  // every cached producer. A heredoc line's synthetic `;` with no second command is still one
  // executed writer.
  if (commands.length !== 1) return [{ reset: true }];
  const command = commands[0]!;
  // A successful standalone send only reads input, so a prior producer survives for another send,
  // even through a shell/reach wrapper; writes and uncertain shell state still reset.
  if (
    maybeSend &&
    !command.grouped &&
    !command.writes &&
    !command.runs?.length &&
    !command.redirectUnsafe &&
    !command.stdinUnsafe &&
    (command.stdinRedirects ?? 0) <= 1
  ) {
    const provenance = { unsafe: false };
    const send = readAcpmuxSend(line, undefined, 0, undefined, undefined, provenance, undefined, commands);
    if (!provenance.unsafe && send?.ownsExit && !send.unsure && !send.others) return [];
  }
  const change = recordedMessageBodyChange(command);
  return change ? [change] : [];
}

// Tool rows are immutable but the turn is rebuilt as calls stream in. Key parsing on tool
// snapshot identity plus command revision so later calls don't reparse earlier lines, at any turn
// length. Weak keys free entries with their snapshots; no entry retains a transcript row.
let recordedBodyCache = new WeakMap<object, { command: string; changes: readonly RecordedMessageBodyChange[] }>();
let recordedBodyParseCount = 0;

export function recordedMessageBodyChangesForTool(tool: {
  id: string;
  command?: string;
}): readonly RecordedMessageBodyChange[] {
  if (!tool.command) return [];
  const cached = recordedBodyCache.get(tool);
  if (cached?.command === tool.command) return cached.changes;
  recordedBodyParseCount += 1;
  const changes = recordedMessageBodyChanges(tool.command);
  recordedBodyCache.set(tool, { command: tool.command, changes });
  return changes;
}

function applyRecordedMessageBodyChange(command: ShellCommand, files: Map<string, ShellWord>): void {
  const change = recordedMessageBodyChange(command);
  if (!change) return;
  if ("reset" in change) {
    files.clear();
    return;
  }
  if (change.text === undefined) files.delete(change.path);
  else files.set(change.path, { text: change.text, literal: true });
}

/** Test-only observability for the revision memo. */
export function resetRecordedMessageBodyCacheForTests(): void {
  recordedBodyCache = new WeakMap();
  recordedBodyParseCount = 0;
}

/** Test-only observability for the revision memo. */
export function recordedMessageBodyParseCountForTests(): number {
  return recordedBodyParseCount;
}

/// What an unclosed quote leaves among a command's scripts: the shell refuses the line, so no
/// send runs (`onlyReads` reads it as no reader).
const UNCLOSED = "\u0000";

/// Redirects that write the file they name.
const WRITES = new Set([">", ">>", ">|", "<>", "&>", "&>>"]);

/// The word at `from` and where it ends; its substitutions' scripts go in `runs`.
function readWord(line: string, from: number, runs: string[] = []): [ShellWord, number] {
  const len = line.length;
  // Plain-word zero-copy fast path: scan forward while characters have no quotes, escapes,
  // expansions, globs, braces or leading `~`.
  let index = from;
  if (index < len && line.charCodeAt(index) !== 126) {
    while (index < len) {
      const c = line.charCodeAt(index);
      if (c < 128 && (CHAR_FLAGS[c]! & F_WORD_STOP) !== 0) break;
      index += 1;
    }
    if (index >= len || (line.charCodeAt(index) < 128 && (CHAR_FLAGS[line.charCodeAt(index)]! & F_META) !== 0)) {
      return [{ text: line.slice(from, index), literal: true }, index];
    }
  }
  let text = index > from ? line.slice(from, index) : "";
  let literal = true;
  let brace = false;
  while (index < len) {
    const c = line.charCodeAt(index);
    if (c < 128 && (CHAR_FLAGS[c]! & F_META) !== 0) break;
    if (c === 39) {
      // Single-quoted string `'...'`
      const close = line.indexOf("'", index + 1);
      const stop = close < 0 ? len : close;
      if (close < 0) runs.push(UNCLOSED);
      if (stop > index + 1) text += line.slice(index + 1, stop);
      index = stop + 1;
    } else if (c === 36 && index + 1 < len && line.charCodeAt(index + 1) === 39) {
      // ANSI-C string `$'...'`
      index += 2;
      let segStart = index;
      while (index < len) {
        const sc = line.charCodeAt(index);
        if (sc === 39) break;
        if (sc === 92 && index + 1 < len) {
          if (index > segStart) text += line.slice(segStart, index);
          const escape = line[index + 1]!;
          // `\x41`, `\u00e9`, octal etc. are not decoded, so the word is not the shown text.
          if (!Object.prototype.hasOwnProperty.call(ANSI_C, escape)) literal = false;
          text += ANSI_C[escape] ?? escape;
          index += 2;
          segStart = index;
        } else {
          index += 1;
        }
      }
      if (index > segStart) text += line.slice(segStart, index);
      if (index >= len) runs.push(UNCLOSED);
      index += 1;
    } else if (c === 34) {
      // Double-quoted string `"..."`
      index += 1;
      let segStart = index;
      while (index < len) {
        const inner = line.charCodeAt(index);
        if (inner === 34) break;
        if (inner === 92 && index + 1 < len) {
          const next = line.charCodeAt(index + 1);
          if (next === 36 || next === 96 || next === 34 || next === 92 || next === 10) {
            if (index > segStart) text += line.slice(segStart, index);
            if (next !== 10) {
              segStart = index + 1;
            } else {
              segStart = index + 2;
            }
            index += 2;
            continue;
          }
          index += 1;
        } else if (inner === 36 || inner === 96) {
          const stop = expansionEnd(line, index, runs);
          if (stop > index + 1) literal = false;
          index = stop;
        } else {
          index += 1;
        }
      }
      if (index > segStart) text += line.slice(segStart, index);
      if (index >= len) runs.push(UNCLOSED);
      index += 1;
    } else if (c === 92) {
      if (index + 1 < len && line.charCodeAt(index + 1) !== 10) text += line[index + 1]!;
      index += 2;
    } else if (c === 36 || c === 96) {
      const stop = expansionEnd(line, index, runs);
      if (stop > index + 1) literal = false;
      text += line.slice(index, stop);
      index = stop;
    } else {
      const segStart = index;
      while (index < len) {
        const uc = line.charCodeAt(index);
        if (uc < 128 && (CHAR_FLAGS[uc]! & F_META) !== 0) break;
        if (uc === 39 || uc === 34 || uc === 92 || uc === 36 || uc === 96) break;
        // An unquoted glob or brace expansion is not the word as typed.
        if (uc === 42 || uc === 63 || uc === 91 || (uc === 125 && brace)) literal = false;
        // `~` at a word's start is a home directory.
        if (uc === 126 && index === from) literal = false;
        if (uc === 123) brace = true;
        index += 1;
      }
      text += line.slice(segStart, index);
    }
  }
  return [{ text, literal }, index];
}

const ANSI_C: Record<string, string> = { n: "\n", t: "\t", r: "\r", "'": "'", '"': '"', "\\": "\\", e: "\u001b" };

/// Where an expansion at `from` (`$name`, `${…}`, `$(…)`, backticks) ends; a lone `$` is one
/// character. Substitution scripts go in `runs`.
function expansionEnd(line: string, from: number, runs: string[] = []): number {
  const len = line.length;
  if (line.charCodeAt(from) === 96) {
    let index = from + 1;
    while (index < len) {
      const c = line.charCodeAt(index);
      if (c === 96) break;
      index += c === 92 ? 2 : 1;
    }
    runs.push(index < len ? line.slice(from + 1, index) : UNCLOSED);
    return Math.min(len, index + 1);
  }
  const nextPos = from + 1;
  if (nextPos >= len) return nextPos;
  const next = line.charCodeAt(nextPos);
  if (next === 40 || next === 123) {
    const close = balancedEnd(line, nextPos);
    if (close < 0) {
      runs.push(UNCLOSED);
      return len;
    }
    // `$((…))` is arithmetic, not a command, but substitutions nested inside it still run, so scan
    // its body for them. `${V:-$(cmd)}` runs cmd too.
    if (next === 40) {
      if (from + 2 < len && line.charCodeAt(from + 2) === 40) {
        const inner = substitutions(line.slice(from + 3, close - 2));
        for (let i = 0; i < inner.length; i += 1) runs.push(inner[i]!);
      } else {
        runs.push(line.slice(from + 2, close - 1));
      }
    } else {
      const inner = substitutions(line.slice(from + 2, close - 1));
      for (let i = 0; i < inner.length; i += 1) runs.push(inner[i]!);
    }
    return close;
  }
  // Equivalent to `/^(?:[A-Za-z_]\w*|[0-9#?$!@*-])/` at `nextPos` without slicing the suffix.
  if ((next >= 65 && next <= 90) || (next >= 97 && next <= 122) || next === 95) {
    let p = nextPos + 1;
    while (p < len) {
      const w = line.charCodeAt(p);
      if ((w >= 65 && w <= 90) || (w >= 97 && w <= 122) || (w >= 48 && w <= 57) || w === 95) p += 1;
      else break;
    }
    return p;
  }
  if (
    (next >= 48 && next <= 57) ||
    next === 35 ||
    next === 63 ||
    next === 36 ||
    next === 33 ||
    next === 64 ||
    next === 42 ||
    next === 45
  ) {
    return nextPos + 1;
  }
  return nextPos;
}

/// Scripts of the command substitutions in an unquoted here-document body.
function substitutions(body: string): string[] {
  if (body.indexOf("$") < 0 && body.indexOf("`") < 0) return [];
  const runs: string[] = [];
  const len = body.length;
  for (let index = 0; index < len;) {
    const c = body.charCodeAt(index);
    if (c === 92) index += 2;
    else if (c === 96 || (c === 36 && index + 1 < len && body.charCodeAt(index + 1) === 40))
      index = expansionEnd(body, index, runs);
    else index += 1;
  }
  return runs;
}

/// End of the bracket at `open`, quotes inside kept whole; -1 if it never closes.
function balancedEnd(line: string, open: number): number {
  const len = line.length;
  const openCode = line.charCodeAt(open);
  const closeCode = openCode === 40 ? 41 : 125;
  let depth = 0;
  for (let index = open; index < len; index += 1) {
    const c = line.charCodeAt(index);
    if (c === 92) index += 1;
    else if (c === 39) {
      const stop = line.indexOf("'", index + 1);
      index = stop < 0 ? len : stop;
    } else if (c === 34) {
      index += 1;
      while (index < len) {
        const dc = line.charCodeAt(index);
        if (dc === 34) break;
        index += dc === 92 ? 2 : 1;
      }
    } else if (c === openCode) depth += 1;
    else if (c === closeCode && --depth === 0) return index + 1;
  }
  return -1;
}

/// Words that only set the stage for the next command.
const RESERVED = new Set(["if", "then", "else", "elif", "do", "while", "until", "!", "time"]);
/// Programs that run the command their arguments give: value-taking options and flags that still
/// run it. Other options (`--help`, `env -S`) are not looked through.
type Runner = { values: ReadonlySet<string>; flags: RegExp };
const RUNNERS: Record<string, Runner> = {
  nohup: { values: new Set(), flags: /^$/ },
  command: { values: new Set(), flags: /^-p$/ },
  exec: { values: new Set(["-a"]), flags: /^-[cl]+$/ },
  nice: { values: new Set(["-n", "--adjustment"]), flags: /^-\d+$/ },
  env: { values: new Set(["-u", "--unset", "-C", "--chdir"]), flags: /^(?:-i|-|--ignore-environment)$/ },
  timeout: {
    values: new Set(["-s", "--signal", "-k", "--kill-after"]),
    flags: /^(?:--foreground|--preserve-status|-v|--verbose)$/,
  },
};
/// Setup or reporting steps: no work a send row would hide.
const SETUP = new Set(["cd", "pushd", "popd", "export", "set", "unset", "true", ":", "wait", "echo", "printf"]);
/// Steps a send's output may pipe through (`| tail -1`): allowed operand counts and options, none
/// reading or writing a file. A numeric word is an option's value (`-n 5`).
const FILTERS: Record<string, { operands: number; options: RegExp; values?: ReadonlySet<string> }> = {
  tail: { operands: 0, options: /^-(?:[nc]?\d*|[qv])$/, values: new Set(["-n", "-c"]) },
  head: { operands: 0, options: /^-(?:[nc]?\d*|[qv])$/, values: new Set(["-n", "-c"]) },
  cat: { operands: 0, options: /^-[AbeEnstuv]+$/ },
  wc: { operands: 0, options: /^-[lwcmL]+$/ },
  grep: { operands: 1, options: /^-[ivcnqxwoEFGPhsHmABC]+\d*$/, values: new Set(["-m", "-A", "-B", "-C"]) },
  jq: { operands: 1, options: /^-(?:[rcjaMSCe]+|-raw-output|-compact-output|-exit-status|-join-output)$/ },
};
/// What a command substitution may run and still only read (`"$(cat note.md)"`).
const READERS = new Set(["cat", "head", "tail", "date", "basename", "dirname", "pwd", "echo", "printf"]);
const SHELLS = new Set(["sh", "bash", "zsh", "dash", "ksh", "fish"]);
/// `reach` options taking a value that still run the command; any other option does something
/// else.
const REACH_VALUES = new Set(["--origin", "--registry", "--timeout"]);
/// Wrappers running their command line on another machine; a send there names a session on that
/// host unless it names its own.
const REMOTES = new Set(["reach", "ssh"]);
/// `ssh` value-taking options and flags that still run the command. -G, -N, -O, -Q, -V, -W and -s
/// do something else.
const SSH_VALUES = "BbcDEeFIiJLlmoPpRSw";
const SSH_FLAGS = "46AaCfgKkMnqTtvXxYy";
/// ssh options that point stdin at /dev/null (`-n`, `-f`): no stream reaches the remote send.
const SSH_NO_STDIN = /^-[^-]*[nf]/;
/// `-o` keys that change what ssh runs or where stdin goes (SessionType=none is -N, StdinNull is
/// -n, LocalCommand runs locally): not a plain remote send.
const SSH_REFUSED_KEYS =
  /^(?:sessiontype|stdinnull|forkafterauthentication|localcommand|permitlocalcommand|remotecommand)\b/i;

/// The host and command line a remote wrapper runs, or nil when no command runs there (other-purpose
/// option, missing value, no host or command).
function remoteRun(
  name: string,
  words: readonly ShellWord[],
): { host: string; inner: ShellWord[]; stdin: boolean } | undefined {
  let at = 1;
  let stdin = true;
  if (name === "reach") {
    while (REACH_VALUES.has(words[at]?.text ?? "")) {
      // A missing or option-like value is a line reach refuses.
      if ((words[at + 1]?.text ?? "-").startsWith("-")) return undefined;
      at += 2;
    }
  } else {
    for (; at < words.length; at++) {
      const word = words[at]!;
      if (!word.literal) return undefined;
      if (word.text === "--") {
        at += 1;
        break;
      }
      if (!word.text.startsWith("-") || word.text === "-") break;
      // A flag cluster, possibly ending in an option with its value (`-tt`, `-qp22`, `-i key`).
      let place = 1;
      for (; place < word.text.length; place++) {
        const letter = word.text[place]!;
        if (SSH_VALUES.includes(letter)) {
          // -E writes a log file: work of its own.
          if (letter === "E") return undefined;
          let value = word.text.slice(place + 1);
          if (!value) {
            if (at + 1 >= words.length) return undefined;
            at += 1;
            value = words[at]!.text;
          }
          // An -o value must be read to know it runs the command (`-i ~/.ssh/key` need not be).
          if (letter === "o" && (!words[at]!.literal || SSH_REFUSED_KEYS.test(value.trim()))) return undefined;
          break;
        }
        if (!SSH_FLAGS.includes(letter)) return undefined;
      }
      if (SSH_NO_STDIN.test(word.text.slice(0, place + 1))) stdin = false;
    }
  }
  const destination = words[at];
  const inner = words.slice(at + 1);
  if (!destination?.literal || destination.text.startsWith("-") || !inner.length) return undefined;
  // `user@host`, `ssh://user@host:22`: the session lives on the host. ssh takes the user up to the
  // last `@`; only the URI form has a port.
  const uri = name === "ssh" ? SSH_URI_RE.exec(destination.text) : null;
  let host = destination.text;
  if (name === "ssh") {
    const rawHost = uri ? uri[1]! : destination.text;
    const atIndex = rawHost.lastIndexOf("@");
    host = atIndex >= 0 ? rawHost.slice(atIndex + 1) : rawHost;
  }
  if (!host) return undefined;
  return { host, inner, stdin };
}
/// `acpmux send`'s value options and flags (`acpmux send --help`).
const SSH_URI_RE = /^ssh:\/\/(.*?)(?::\d+)?$/;
const SHELL_VAR_EXPAND_RE = /\$(?:\{(\w+)\}|(\d|[A-Za-z_]\w*))/g;
const SHELL_VAR_META_RE = /[$`]/;
const SEND_VALUES = new Set(["--timeout", "--on-permission", "--stall", "--prompt-id", "--from", "--supersede"]);
/// Values clap checks (`--timeout 30`, `--on-permission deny`).
const SEND_VALUE_FORMS: Record<string, RegExp> = {
  "--timeout": /^\d+$/,
  "--stall": /^\d+$/,
  "--on-permission": /^(?:wait|deny|fail)$/,
};
const SEND_FLAGS = new Set(["--json", "--steer", "--no-steer", "--suppress-reads", "--no-wait", "-q", "--quiet"]);
/// `acpmux`'s own flags, allowed before `send`.
const ACPMUX_FLAGS = new Set(["--json", "--suppress-reads"]);

const ASSIGNMENT = /^[A-Za-z_]\w*=/;
const ACP_WORD_RE = /\bacp/;
const TIMEOUT_DURATION_RE = /^\d+(?:\.\d+)?[smhd]?$/;
const SHORT_HELP_FLAG_RE = /^-[a-zA-Z]*h/;
const own = (record: object, key: string) => Object.prototype.hasOwnProperty.call(record, key);
const program = (word: ShellWord | undefined) => {
  if (!word?.literal) return "";
  const slash = word.text.lastIndexOf("/");
  return slash >= 0 ? word.text.slice(slash + 1) : word.text;
};

/// The command a wrapper runs, minus assignments, `env`, `timeout`, `nohup` and the like.
function unwrapped(words: readonly ShellWord[]): readonly ShellWord[] {
  if (words.length === 0) return words;
  const first = words[0]!;
  const firstName = program(first);
  if (
    !(first.literal && (ASSIGNMENT.test(first.text) || RESERVED.has(first.text))) &&
    !own(RUNNERS, firstName) &&
    firstName !== "gtimeout" &&
    firstName !== "perl"
  ) {
    return words;
  }
  let rest = [...words];
  for (let guard = 0; guard < 16 && rest.length; guard++) {
    const head = rest[0]!;
    const name = program(head);
    if (head.literal && (ASSIGNMENT.test(head.text) || RESERVED.has(head.text))) rest = rest.slice(1);
    else if (own(RUNNERS, name) || name === "gtimeout") {
      const runner = RUNNERS[name === "gtimeout" ? "timeout" : name]!;
      const after = afterOptions(rest.slice(1), runner, name === "env");
      if (!after) return rest;
      // `timeout [OPTIONS] DURATION COMMAND…`: duration is a number with optional unit.
      if (runner === RUNNERS.timeout && !TIMEOUT_DURATION_RE.test(after[0]?.text ?? "")) return rest;
      rest = runner === RUNNERS.timeout ? after.slice(1) : after;
    } else if (name === "perl") {
      // `perl -e 'alarm N; exec @ARGV' COMMAND…`: a script that only runs its arguments.
      const flag = rest[1]?.text;
      if ((flag !== "-e" && flag !== "-E") || !PERL_EXEC.test(rest[2]?.text ?? "")) return rest;
      rest = rest.slice(3);
    } else return rest;
  }
  return rest;
}

/// `alarm N; exec @ARGV` and nothing else.
const PERL_EXEC = /^\s*alarm\s+\d+\s*;\s*exec\s+@ARGV\s*;?\s*$/;

/// Words after a runner's options (and `env`'s assignments), or nil at an option that doesn't run the command.
function afterOptions(words: ShellWord[], runner: Runner, assignments = false): ShellWord[] | undefined {
  let index = 0;
  while (index < words.length) {
    const text = words[index]!.text;
    if (text === "--") return words.slice(index + 1);
    const eq = text.indexOf("=");
    const name = eq >= 0 ? text.slice(0, eq) : text;
    if (assignments && ASSIGNMENT.test(text)) index += 1;
    else if (runner.values.has(name)) {
      // A value that looks like an option is missing: the runner refuses the line.
      if (eq < 0 && (words[index + 1]?.text ?? "-").startsWith("-")) return undefined;
      index += eq >= 0 ? 1 : 2;
    } else if (text.startsWith("-") && (text.length > 1 || assignments)) {
      if (!runner.flags.test(text)) return undefined;
      index += 1;
    } else break;
  }
  return words.slice(index);
}

/// The send a line makes, or nil if it makes none, several, or does other work.
export function acpmuxSend(
  line: string,
  host?: string,
  depth = 0,
  priorFiles?: ReadonlyMap<string, string>,
  // A wrapper's recorded stdin, inherited unless the inner command replaces it.
  inheritedStdin?: ShellWord | "file",
): AcpmuxSend | undefined {
  return readAcpmuxSend(line, host, depth, priorFiles, inheritedStdin, undefined, { sends: 0, opaque: false });
}

type SendScan = { sends: number; opaque: boolean };

function readAcpmuxSend(
  line: string,
  host: string | undefined,
  depth: number,
  priorFiles?: ReadonlyMap<string, string>,
  inheritedStdin?: ShellWord | "file",
  provenance?: { unsafe: boolean },
  scan?: SendScan,
  parsedCommands?: readonly ShellCommand[],
): AcpmuxSend | undefined {
  const sendScan = scan ?? { sends: 0, opaque: false };
  if (depth > 3) {
    sendScan.opaque = true;
    return undefined;
  }
  if (!mayContainSend(line)) return undefined;
  const commands = parsedCommands ?? shellCommands(line);
  // File-backed bodies come only from writers recorded this turn; resolving a path never reads the host filesystem.
  const recordedFiles = new Map<string, ShellWord>();
  if (priorFiles) {
    for (const [path, text] of priorFiles) recordedFiles.set(path, { text, literal: true });
  }
  // A line with several simple commands is opaque. Producer inference is for a standalone writer; cross-tool calls use the bounded turn map.
  const uncertainControlFlow =
    commands.length > 1 || commands.some((command) => command.op !== "" && command.op !== ";");
  // A chain of bare cats only forwards the wrapper's captured stdin. Other compound work stays opaque.
  const forwardingPipeline =
    commands.length > 1 &&
    commands.every(
      (command, index) =>
        !command.grouped &&
        !command.writes &&
        !command.runs?.length &&
        !command.redirectUnsafe &&
        !command.stdinUnsafe &&
        (index === commands.length - 1
          ? command.op === "" || command.op === ";"
          : command.op === "|" &&
            command.words.length === 1 &&
            program(command.words[0]) === "cat" &&
            !command.stdin &&
            !command.stdinRedirects),
    );
  // A send piped only through filters that read nothing else (`… < note.md 2>&1 | tail -1`) has no step that could write its file, so the turn's bodies hold.
  const filteredSend =
    commands.length > 1 &&
    commands[0]!.op === "|" &&
    commands.slice(1).every((command, index, rest) => {
      const words = unwrapped(command.words);
      const name = program(words[0]);
      return (
        !command.grouped &&
        !command.writes &&
        !command.runs?.length &&
        !command.redirectUnsafe &&
        !command.stdinUnsafe &&
        !command.stdin &&
        !command.stdinRedirects &&
        (index === rest.length - 1 ? command.op === "" || command.op === ";" : command.op === "|") &&
        own(FILTERS, name) &&
        onlyFilters(words.slice(1), FILTERS[name]!)
      );
    });
  if (uncertainControlFlow && !filteredSend) {
    recordedFiles.clear();
    if (!forwardingPipeline) {
      inheritedStdin = undefined;
      if (provenance) provenance.unsafe = true;
    }
  }
  let found: AcpmuxSend | undefined;
  let at = -1;
  /// The send came from `acpmux send`'s own words, not a nested line.
  let direct = false;
  /// Commands that send, read or not (`acpmux send "$LANE" hi` has an unknown target).
  for (let index = 0; index < commands.length; index += 1) {
    const command = commands[index]!;
    // Apply producer events in shell order first, so a later unknown write or shadowing redirect can't reuse an earlier heredoc body.
    const words = unwrapped(command.words);
    const name = program(words[0]);
    const isSendCommand =
      ((name === "acpmux" || name === "acpmux-debug-cli") && words.some((word) => word.text === "send")) ||
      (name === "cmux" && words[1]?.text === "acp" && words[2]?.text === "send");
    if (
      (isSendCommand || REMOTES.has(name) || SHELLS.has(name)) &&
      (command.grouped ||
        command.writes ||
        command.runs?.length ||
        // A redirect that writes no file and leaves stdin alone (`2>&1`, `>/dev/null`) can't change what the send reads; `writes` and `stdinUnsafe` cover the rest.
        (command.redirectUnsafe && !isSendCommand) ||
        (command.stdinUnsafe && command.stdin !== "file"))
    ) {
      recordedFiles.clear();
      inheritedStdin = undefined;
      if (provenance) provenance.unsafe = true;
    }
    let send: AcpmuxSend | undefined;
    if (REMOTES.has(name)) {
      const remote = remoteRun(name, words);
      if (remote && remote.inner.every((word) => word.literal))
        send = readAcpmuxSend(
          remote.inner.map((word) => word.text).join(" "),
          remote.host,
          depth + 1,
          // Remote script paths belong to that host. Only stdin the local wrapper opened is known; remote redirects resolve independently.
          undefined,
          remote.stdin ? stdinOf(commands, index, recordedFiles, inheritedStdin) : undefined,
          provenance,
          sendScan,
        );
      // A host or command that is not literal (`reach "$H" "$CMD"`) may hold a send of its own.
      else if (remote || words.slice(1).some((word) => !word.literal || /\bacp/.test(word.text)))
        sendScan.opaque = true;
    } else if (SHELLS.has(name)) {
      // `-c` among options before the first operand (`bash script -c …` runs script).
      let flag = -1;
      // Only options that still run the script (`-n` only checks, `-o` takes a value).
      for (let place = 1; place < words.length && words[place]!.text.startsWith("-"); place++) {
        if (!/^-[cilex]+$/.test(words[place]!.text)) break;
        if (words[place]!.text.includes("c")) {
          flag = place;
          break;
        }
      }
      const script = flag > 0 ? words[flag + 1] : undefined;
      if (script?.literal) {
        const filesMap = new Map<string, string>();
        for (const [path, body] of recordedFiles) filesMap.set(path, body.text);
        send = readAcpmuxSend(
          script.text,
          host,
          depth + 1,
          filesMap,
          stdinOf(commands, index, recordedFiles, inheritedStdin),
          provenance,
          sendScan,
        );
      } else if (flag > 0) sendScan.opaque = true;
    } else if (name === "acpmux" || name === "acpmux-debug-cli") {
      let sub = 1;
      while (ACPMUX_FLAGS.has(words[sub]?.text ?? "")) sub += 1;
      if (words[sub]?.text === "send") {
        sendScan.sends += 1;
        send = sendArgs(
          words.slice(sub + 1),
          stdinOf(commands, index, recordedFiles, inheritedStdin),
          host,
          pathOf(command),
        );
      }
    } else if (name === "cmux" && words[1]?.text === "acp" && words[2]?.text === "send") {
      sendScan.sends += 1;
      send = sendArgs(words.slice(3), stdinOf(commands, index, recordedFiles, inheritedStdin), host, pathOf(command));
    }
    if (!uncertainControlFlow && !send) applyRecordedMessageBodyChange(command, recordedFiles);
    if (sendScan.sends > 1) return undefined;
    if (send) {
      if (found) return undefined;
      found = send;
      at = index;
      direct = !REMOTES.has(name) && !SHELLS.has(name);
    }
  }
  if (!found) {
    // A substitution can hold a send the nested parser can't resolve (dynamic target). Scan its runs so an outer send isn't taken as the only message; quoted mentions give no runs.
    outer: for (let i = 0; i < commands.length; i += 1) {
      const runs = commands[i]!.runs;
      if (!runs) continue;
      for (let j = 0; j < runs.length; j += 1) {
        const script = runs[j]!;
        if (!onlyReads(script, depth) && ACP_WORD_RE.test(script)) {
          sendScan.opaque = true;
          break outer;
        }
      }
    }
  }
  if (!found || sendScan.sends > 1 || sendScan.opaque) return undefined;
  // Other work: any step beyond setup, reporting, feeding or filtering the send, a file write, or a substitution that does more than read. The row counts it ("and 1 more"). A refused line (unclosed quote), a send inside a substitution, or `exit` before the send gives no send row.
  let others = found.others ?? 0;
  let pipedFromSend = false;
  for (const [index, command] of commands.entries()) {
    pipedFromSend = index > at && commands[index - 1]!.op === "|" && (index === at + 1 || pipedFromSend);
    const runs = command.runs;
    let hasBusy = false;
    if (runs) {
      for (let j = 0; j < runs.length; j += 1) {
        const script = runs[j]!;
        if (script === UNCLOSED) return undefined;
        if (!onlyReads(script, depth)) {
          if (ACP_WORD_RE.test(script)) {
            // A substitution or unquoted here-document can run a nested send, so the descriptor is unsafe to resolve; mark the outer scan opaque so a later send isn't taken as the only message.
            sendScan.opaque = true;
            return undefined;
          }
          hasBusy = true;
        }
      }
    }
    const words = unwrapped(command.words);
    const name = program(words[0]);
    if (name === "exit" && index < at) return undefined;
    if (command.writes || hasBusy) others += 1;
    else if (index === at) continue;
    else if (SETUP.has(name) || command.words.every((word) => word.literal && ASSIGNMENT.test(word.text))) continue;
    else if (forwardingPipeline && index < at) continue;
    // A filter reads the send's output only when nothing else is its stdin (`| tail -1 < log`).
    else if (pipedFromSend && !command.stdin && own(FILTERS, name) && onlyFilters(words.slice(1), FILTERS[name]!))
      continue;
    // `cat <<EOF | acpmux send x -`: cat only hands the send its text.
    else if (name === "cat" && index === at - 1 && command.op === "|" && command.words.length === 1) continue;
    else others += 1;
  }
  const send: AcpmuxSend = { ...found };
  delete send.others;
  delete send.ownsExit;
  delete send.unsure;
  if (others) send.others = others;
  // A nested line (`reach host '…'`, `bash -c '…'`) passes on whether its send owns the status and surely ran.
  const before = commands.slice(0, at).map((command) => command.op);
  const skippable = before.includes("||");
  if (found.unsure || skippable || before.includes("&&")) send.unsure = true;
  // `! acpmux send …` inverts the status: it isn't the send's.
  const inverted = commands[at]!.words[0]?.literal === true && commands[at]!.words[0]!.text === "!";
  const last = !inverted && at === commands.length - 1 && commands[at]!.op !== "|" && commands[at]!.op !== "&";
  if (last && !skippable && (direct || found.ownsExit)) send.ownsExit = true;
  return send;
}

/// Whether a filter's words are only its options, their numbers (`-n 5`), and at most its operands.
function onlyFilters(words: readonly ShellWord[], filter: (typeof FILTERS)[string]): boolean {
  let operands = 0;
  for (const [index, word] of words.entries()) {
    if (!word.literal) return false;
    if (word.text.length > 1 && word.text.startsWith("-")) {
      if (!filter.options.test(word.text)) return false;
    } else if (filter.values?.has(words[index - 1]?.text ?? "") && /^\+?\d+$/.test(word.text)) continue;
    else if (++operands > filter.operands) return false;
  }
  return true;
}

/// Whether a substitution's script only reads, writing nothing.
function onlyReads(script: string, depth: number): boolean {
  if (depth > 3) return false;
  return shellCommands(script).every(
    (command) =>
      !command.writes &&
      READERS.has(program(command.words[0])) &&
      (command.runs ?? []).every((inner) => onlyReads(inner, depth + 1)),
  );
}

/// The stdin text of the command at `index`: its here-document/string, or an `echo`, `printf` or bare-cat chain piped in.
function stdinOf(
  commands: readonly ShellCommand[],
  index: number,
  recordedFiles: ReadonlyMap<string, ShellWord>,
  inheritedStdin?: ShellWord | "file",
): ShellWord | "file" | undefined {
  // Walk bare-cat pipes iteratively so a long chain uses constant stack.
  while (true) {
    const command = commands[index]!;
    // Any competing stdin source (even a later fd-0 output or here-string) makes the source ambiguous; with stdinUnsafe, don't fall back to a recorded file.
    if (command.stdinUnsafe) return undefined;
    const own = command.stdin;
    if (own) {
      if (own === "file" && command.stdinFile?.literal) return recordedFiles.get(command.stdinFile.text) ?? own;
      return own;
    }
    const before = commands[index - 1];
    // Its stdout sent elsewhere (`echo x >/dev/null | …`), nothing comes down the pipe.
    if (before?.op !== "|") return inheritedStdin;
    if (before.stdout || before.stdinUnsafe) return undefined;
    const words = unwrapped(before.words);
    const name = program(words[0]);
    if (name === "cat" && words.length === 1) {
      index -= 1;
      continue;
    }
    if (name === "echo") {
      let start = 1;
      while (start < words.length && ECHO_FLAG_RE.test(words[start]!.text)) start += 1;
      let text = "";
      let allLiteral = true;
      for (let i = start; i < words.length; i += 1) {
        const word = words[i]!;
        if (i > start) text += " ";
        text += word.text;
        if (!word.literal) allLiteral = false;
      }
      // zsh's echo, and bash's with -e, expands backslash escapes.
      return { text, literal: allLiteral && !text.includes("\\") };
    }
    // `printf 'text\n'`: its format is the text when it formats nothing.
    if (name === "printf" && words.length === 2) {
      const format = words[1]!;
      return {
        text: format.text.replace(PRINTF_NEWLINE_RE, "\n").replace(PRINTF_TAB_RE, "\t"),
        literal: format.literal && !PRINTF_UNSAFE_RE.test(format.text.replace(PRINTF_NT_RE, "")),
      };
    }
    if (name === "printf") return { text: "", literal: false };
    return undefined;
  }
}

const ECHO_FLAG_RE = /^-[neE]+$/;
const PRINTF_NEWLINE_RE = /\\n/g;
const PRINTF_TAB_RE = /\\t/g;
const PRINTF_NT_RE = /\\[nt]/g;
const PRINTF_UNSAFE_RE = /[%\\]/;

/// The literal path a command's `< path` stdin names.
const pathOf = (command: ShellCommand) => (command.stdinFile?.literal ? command.stdinFile.text : undefined);

/// `acpmux send [OPTIONS] [SESSION] [PROMPT]...` as clap reads it: options anywhere until `--`, first other word the session, rest the prompt; none or `-` reads stdin.
function sendArgs(
  args: readonly ShellWord[],
  stdin: ShellWord | "file" | undefined,
  host?: string,
  /// The path of a literal `< path` stdin.
  stdinPath?: string,
) {
  const positional: ShellWord[] = [];
  let noWait = false;
  let steer: string | undefined;
  let options = true;
  for (let index = 0; index < args.length; index++) {
    const word = args[index]!;
    const text = word.text;
    if (options && text === "--") options = false;
    else if (options && text.startsWith("-") && text !== "-") {
      const eq = text.indexOf("=");
      const name = eq >= 0 ? text.slice(0, eq) : text;
      // `--status ID` reads a delivery's state; help prints usage. Neither sends.
      if (name === "--status" || name === "--help" || SHORT_HELP_FLAG_RE.test(name)) return undefined;
      // An unknown option, a value on a flag, or both --steer and --no-steer fail the call: nothing is sent.
      if (SEND_FLAGS.has(name) ? eq >= 0 : !SEND_VALUES.has(name)) return undefined;
      if (name === "--steer" || name === "--no-steer") {
        if (steer && steer !== name) return undefined;
        steer = name;
      }
      if (name === "--no-wait") noWait = true;
      if (SEND_VALUES.has(name)) {
        const value = text.includes("=") ? text.slice(name.length + 1) : args[++index]?.text;
        // clap rejects bad values and missing values (or ones that look like options), failing the call.
        if (value === undefined || (!text.includes("=") && value.startsWith("-"))) return undefined;
        if (!(SEND_VALUE_FORMS[name]?.test(value) ?? true)) return undefined;
      }
    } else positional.push(word);
  }
  const session = positional[0];
  if (!session?.literal || !session.text.trim()) return undefined;
  const words = positional.slice(1);
  const fromStdin = words.length === 0 || (words.length === 1 && words[0]!.text === "-");
  const said = fromStdin ? (stdin === "file" ? undefined : stdin) : undefined;
  const text = fromStdin
    ? said?.literal
      ? said.text
      : undefined
    : words.every((word) => word.literal)
      ? words.map((word) => word.text).join(" ")
      : undefined;
  const name = session.text.trim();
  const target = host && !/[/:]/.test(name) ? `${host}/${name}` : name;
  // Words unknown but their source known: `"$(cat note.md)"` or `< note.md` stdin.
  const file = text?.trim()
    ? undefined
    : fromStdin
      ? stdin === "file"
        ? stdinPath
        : undefined
      : words.length === 1
        ? readFileOf(words[0]!.text)
        : undefined;
  return { target, ...(text?.trim() && { text }), ...(file && { file }), noWait } satisfies AcpmuxSend;
}

/// `$(cat PATH)`, `$(cat -- PATH)`, `$(<PATH)` or `$(< PATH)` with PATH one expansion-free word (quotes allowed): the file a prompt word reads, else nil.
const READ_FILE = /^\$\((?:\s*cat\s+(?:--\s+)?|\s*<\s*)(["']?)([^\s"'$`;&|<>()]+)\1\s*\)$/;
function readFileOf(text: string): string | undefined {
  return READ_FILE.exec(text)?.[2];
}

// Several messages from one shell call (a coordinator's batch), each drawn as its own sent-message row (Leo 2026-10-30: "these should be properly rendered too/acpmux batch send
// tools given to you rendered consistently with other stuff"). Shapes read:
//   s(){ acpmux send --no-wait --from me "$1" "$(cat "$2")" 2>&1 | tail -1; }; s a a.md; s b b.md
//   for lane in a b c; do acpmux send --no-wait "$lane" "$(cat "/tmp/briefs/$lane.md")"; done
//   acpmux send a 'one' && acpmux send b 'two'
// Function `$1`…`$9` take each call's words, a `for` loop's `$NAME` each word, and a file-reading prompt names that file. A target still an expansion (`"$LANE"`, glob, `while read`), a script-running wrapper (`bash -c`, `reach`), a send in a substitution, or over `BATCH_CAP` sends leaves a command row: nothing is guessed. Other work is counted as for a single send (`others`); the command stays behind Raw.

/// One message of a batch, as its row names it.
export type AcpmuxBatchSend = { target: string; text?: string; file?: string; noWait: boolean };
export type AcpmuxSendBatch = { sends: AcpmuxBatchSend[]; others?: number };

/// More sends than this stay a command row: no unbounded fan-out in the transcript.
const BATCH_CAP = 64;
const FUNCTION_HEAD = /(?:function[ \t]+)?([A-Za-z_][\w-]*)[ \t]*\([ \t]*\)[ \t\n]*\{/y;
const FUNCTION_KEYWORD = /function[ \t]+([A-Za-z_][\w-]*)[ \t\n]*\{/y;
const NAME = /^[A-Za-z_]\w*$/;
/// Words that start or branch a construct whose body may not run.
const CONDITIONAL = new Set(["while", "until", "if", "then", "elif", "else", "fi", "case", "esac", "select"]);
/// `$(<path)`: bash's file read, nothing else.
const READS_FILE = /^\s*<\s*[^\s;&|<>()]+\s*$/;

const EMPTY_FUNCTIONS: ReadonlyMap<string, string> = new Map();
const EMPTY_RECORDED_FILES: ReadonlyMap<string, ShellWord> = new Map();
const EMPTY_BATCH_VALUES: ReadonlyMap<string, string> = new Map();

/// The line minus function definitions, plus their bodies by name; nil if a definition never closes. A line with a here-document is kept as is, defining no function.
function splitFunctions(line: string): { rest: string; functions: ReadonlyMap<string, string> } | undefined {
  // Without `{`, no function definition can exist; with `<<`, here-document lines define no function.
  if (line.indexOf("{") < 0 || line.indexOf("<<") >= 0) return { rest: line, functions: EMPTY_FUNCTIONS };
  const functions = new Map<string, string>();
  const len = line.length;
  let rest = "";
  let segStart = 0;
  let index = 0;
  let start = true;
  while (index < len) {
    const c = line.charCodeAt(index);
    if (c === 32 || c === 9 || c === 13) {
      index += 1;
      continue;
    }
    if (start) {
      FUNCTION_HEAD.lastIndex = index;
      FUNCTION_KEYWORD.lastIndex = index;
      const head = FUNCTION_HEAD.exec(line) ?? FUNCTION_KEYWORD.exec(line);
      if (head) {
        const open = index + head[0].length - 1;
        const close = balancedEnd(line, open);
        if (close < 0) return undefined;
        functions.set(head[1]!, line.slice(open + 1, close - 1));
        if (index > segStart) rest += line.slice(segStart, index);
        rest += ";";
        index = close;
        segStart = close;
        start = false;
        continue;
      }
    }
    if (c === 35 && start) {
      if (index > segStart) rest += line.slice(segStart, index);
      const nl = line.indexOf("\n", index + 1);
      index = nl < 0 ? len : nl;
      segStart = index;
      continue;
    }
    if (c === 59 || c === 38 || c === 124 || c === 40 || c === 41 || c === 123 || c === 125 || c === 10) {
      index += 1;
      start = true;
      continue;
    }
    if (c === 60 || c === 62) {
      index += 1;
      continue;
    }
    const [, next] = readWord(line, index);
    index = Math.max(next, index + 1);
    start = false;
  }
  if (segStart === 0) return { rest: line, functions };
  if (index > segStart) rest += line.slice(segStart, index);
  return { rest, functions };
}

/// A word with known batch values put in (`$1`…`$9`, loop `$NAME`, `${NAME}`); literal again when no expansion is left.
function bound(word: ShellWord, values: ReadonlyMap<string, string>): ShellWord {
  if (word.literal || !values.size) return word;
  const text = word.text.replace(SHELL_VAR_EXPAND_RE, (whole, braced, bare) => {
    const value = values.get(braced ?? bare);
    return value ?? whole;
  });
  return { text, literal: !SHELL_VAR_META_RE.test(text) };
}

/// The messages a shell call sends as a batch; nil unless it can be named in full.
export function acpmuxSendBatch(line: string): AcpmuxSendBatch | undefined {
  return readAcpmuxSendBatch(line);
}

function readAcpmuxSendBatch(line: string, parsedCommands?: readonly ShellCommand[]): AcpmuxSendBatch | undefined {
  if (!mayContainSend(line)) return undefined;
  const split = parsedCommands ? { rest: line, functions: EMPTY_FUNCTIONS } : splitFunctions(line);
  if (!split) return undefined;
  const sends: AcpmuxBatchSend[] = [];
  let others = 0;
  let refused = false;
  const walk = (commands: readonly ShellCommand[], values: ReadonlyMap<string, string>, depth: number) => {
    if (depth > 3) {
      refused = true;
      return;
    }
    let loop: { name: string; words: string[]; body: ShellCommand[]; nested: number } | undefined;
    for (const [index, command] of commands.entries()) {
      if (refused) return;
      const head = command.words[0];
      if (loop) {
        const first = head?.literal ? head.text : "";
        if (first === "for" || first === "while" || first === "until") loop.nested += 1;
        if (first === "done" && command.words.length === 1 && loop.nested-- === 0) {
          const { name, words, body } = loop;
          loop = undefined;
          for (const word of words) walk(body, new Map([...values, [name, word]]), depth + 1);
          continue;
        }
        loop.body.push(command);
        continue;
      }
      if (head?.literal && head.text === "for" && command.words[2]?.text === "in") {
        const name = command.words[1];
        const words = command.words.slice(3).map((word) => bound(word, values));
        if (!name?.literal || !NAME.test(name.text) || !words.every((word) => word.literal)) {
          refused = true;
          return;
        }
        loop = { name: name.text, words: words.map((word) => word.text), body: [], nested: 0 };
        continue;
      }
      // A `while`/`until` loop's targets come from what it reads, unknown here. A send after `exit` or `||` may not run (the single reader refuses those too).
      if ((head?.literal && CONDITIONAL.has(head.text)) || program(head) === "exit" || command.op === "||") {
        refused = true;
        return;
      }
      const rawWords = unwrapped(command.words);
      const words = values.size === 0 ? rawWords : rawWords.map((word) => bound(word, values));
      // Bare reserved words (`do`, `then`) do nothing.
      if (!words.length && !command.writes && !command.runs?.length) continue;
      const name = program(words[0]);
      const runs = command.runs ?? [];
      if (runs.includes(UNCLOSED)) {
        refused = true;
        return;
      }
      const body = split.functions.get(name);
      if (body !== undefined) {
        const args = new Map(values);
        for (let at = 1; at <= 9; at++) {
          const arg = words[at];
          // An argument still an expansion leaves its uses unknown.
          if (arg?.literal) args.set(String(at), arg.text);
          else args.delete(String(at));
        }
        walk(shellCommands(body), args, depth + 1);
        continue;
      }
      let sub = 1;
      while (ACPMUX_FLAGS.has(words[sub]?.text ?? "")) sub += 1;
      const args =
        (name === "acpmux" || name === "acpmux-debug-cli") && words[sub]?.text === "send"
          ? words.slice(sub + 1)
          : name === "cmux" && words[1]?.text === "acp" && words[2]?.text === "send"
            ? words.slice(3)
            : undefined;
      // A substitution doing more than read is its own work and may send; a wrapper running a script with a send isn't read as a batch.
      let hasBusy = false;
      for (let j = 0; j < runs.length; j += 1) {
        const script = runs[j]!;
        if (!onlyReads(script, depth) && !READS_FILE.test(script)) {
          if (ACP_WORD_RE.test(script)) {
            refused = true;
            return;
          }
          hasBusy = true;
        }
      }
      if (SHELLS.has(name) || REMOTES.has(name)) {
        for (let j = 0; j < command.words.length; j += 1) {
          if (ACP_WORD_RE.test(command.words[j]!.text)) {
            refused = true;
            return;
          }
        }
      }
      if (args) {
        // A send that also writes a file or runs a non-reading substitution is other work, counted as for a single send.
        if (command.writes || hasBusy) others += 1;
        const send = sendArgs(args, stdinOf(commands, index, EMPTY_RECORDED_FILES), undefined, pathOf(command));
        if (!send) {
          // `--status`, `--help`, a malformed line, or a target still an expansion.
          refused = true;
          return;
        }
        if (sends.length >= BATCH_CAP) {
          refused = true;
          return;
        }
        sends.push(send);
        continue;
      }
      if (command.writes || hasBusy) others += 1;
      else if (!words.length) continue;
      else if (SETUP.has(name) || name === "done" || name === "sleep") continue;
      else if (
        commands[index - 1]?.op === "|" &&
        !command.stdin &&
        own(FILTERS, name) &&
        onlyFilters(words.slice(1), FILTERS[name]!)
      )
        continue;
      else if (name === "cat" && command.op === "|" && command.words.length === 1) continue;
      else others += 1;
    }
    // A loop left open: the shell refuses the line.
    if (loop) refused = true;
  };
  walk(parsedCommands ?? shellCommands(split.rest), EMPTY_BATCH_VALUES, 0);
  if (refused || !sends.length) return undefined;
  return { sends, ...(others && { others }) };
}

/// What each `--no-wait` send of a batch printed, in order, when every output is one line (`2>&1 | tail -1`): the daemon's intake or acpmux's error.
const BATCH_LINE = /^(?:(queued|steered|delivered)\b|acpmux: [a-z_]+: )/;

/// One message of a shell call with its state: a single send (`acpmuxSendCall`) or a batch's (`acpmuxSendBatch`); `index`/`count` place it in the batch.
export type AcpmuxSendCallPart = AcpmuxSendCall & {
  index?: number;
  count?: number;
  /// How the daemon took this message, from its line of the batch output.
  delivery?: "queued" | "delivered";
};

/// A batch's message states. A message whose output line says how it went takes that; others take the call's: sending while running, sent on success, `ended` (unknown) on failure or an unmatched error.
function batchCalls(tool: Tool, batch: AcpmuxSendBatch): AcpmuxSendCallPart[] {
  const background = tool.background?.state;
  const running = tool.status === "pending" || tool.status === "in_progress" || background === "running";
  const failed =
    tool.status === "failed" ||
    (tool.exitCode !== undefined && tool.exitCode !== 0) ||
    background === "failed" ||
    background === "stopped";
  const output = tool.output ?? "";
  const lines = output
    .split("\n")
    .map((text) => text.trim())
    .filter((text) => text && !/^Exit code \d+$/.test(text));
  const matched = lines.length <= batch.sends.length && lines.every((text) => BATCH_LINE.test(text));
  const error = SEND_ERROR.test(output);
  const count = batch.sends.length;
  return batch.sends.map((send, index): AcpmuxSendCallPart => {
    const said = matched ? BATCH_LINE.exec(lines[index] ?? "") : null;
    const state: SendState = said
      ? said[1]
        ? "sent"
        : "failed"
      : running
        ? "sending"
        : failed || error
          ? "ended"
          : "sent";
    const delivery = said?.[1] ? (said[1] === "queued" ? "queued" : "delivered") : undefined;
    return {
      ...send,
      state,
      index,
      count,
      ...(batch.others && { others: batch.others }),
      ...(delivery && { delivery }),
    };
  });
}

// Every streamed update rebuilds the turn's groups (toolGroups.ts), but a call's snapshot changes only with that call: memoize by snapshot identity and revision so unrelated tokens never reparse this command.
type SendCallsMemo = {
  command: string;
  status: Tool["status"];
  output: string | undefined;
  exitCode: number | undefined;
  background: string | undefined;
  calls: readonly AcpmuxSendCallPart[] | undefined;
};
let sendCallsCache = new WeakMap<object, SendCallsMemo>();
let sendCallsParseCount = 0;

/// The messages a shell call sends with their states: one for a single `acpmux send`, several for a batch, nil otherwise. Memoized per snapshot unless recorded message files are in play (they depend on earlier calls).
export function acpmuxSendCalls(
  tool: Tool,
  priorFiles?: ReadonlyMap<string, string>,
): readonly AcpmuxSendCallPart[] | undefined {
  if (tool.kind !== "execute" || !tool.command) return undefined;
  const memoizable = !priorFiles?.size;
  if (memoizable) {
    const memo = sendCallsCache.get(tool);
    if (
      memo &&
      memo.command === tool.command &&
      memo.status === tool.status &&
      memo.output === tool.output &&
      memo.exitCode === tool.exitCode &&
      memo.background === tool.background?.state
    )
      return memo.calls;
  }
  sendCallsParseCount += 1;
  let calls: readonly AcpmuxSendCallPart[] | undefined;
  if (mayContainSend(tool.command)) {
    const parsedCommands = shellCommands(tool.command);
    const single = acpmuxSendCallWithParsed(tool, priorFiles, parsedCommands);
    if (single) calls = [single];
    else {
      // Reuse `parsedCommands` whenever no function definition is possible (`{` absent or heredoc present).
      const reusable = tool.command.indexOf("{") < 0 || tool.command.indexOf("<<") >= 0 ? parsedCommands : undefined;
      const batch = readAcpmuxSendBatch(tool.command, reusable);
      calls = batch ? batchCalls(tool, batch) : undefined;
    }
  }
  if (memoizable)
    sendCallsCache.set(tool, {
      command: tool.command,
      status: tool.status,
      output: tool.output,
      exitCode: tool.exitCode,
      background: tool.background?.state,
      calls,
    });
  return calls;
}

/** Test-only: times `acpmuxSendCalls` parsed a command instead of using its memo. */
export function acpmuxSendCallsParseCountForTests(): number {
  return sendCallsParseCount;
}

/** Test-only: forget every memoized reading. */
export function resetAcpmuxSendCallsCacheForTests(): void {
  sendCallsCache = new WeakMap();
  sendCallsParseCount = 0;
}
