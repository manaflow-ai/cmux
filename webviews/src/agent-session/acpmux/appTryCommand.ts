// l10n-allow-file: shell commands and the prompt an agent reads, never interface text.
/// `/try …` in a chat: run another build of cmux in this app (`cmux app try`), from the composer.
///
/// Leo (2026-12-01, ask-354cb81d66): "anyways for stuff like cmux app try 71655 but how does it even
/// work/where do i run it from? do i have to run it from teh app? can't i test it against another
/// build/copy on my computer that may or may not already be running? what is the / command in the
/// composer in the app for stuff like that"
///
/// As with `/customize` (customizeCommand.ts), the chat's own agent runs the command on this Mac, so
/// the person sees what it did and can ask about it; the text is what their message shows.

const UNICODE_WS_RE = /\s/;

function isWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  return c === 0x00a0 || c === 0xfeff || (c >= 0x2000 && c <= 0x200a) || UNICODE_WS_RE.test(text[index]!);
}

function isSafeShellWord(text: string): boolean {
  const len = text.length;
  if (len === 0) return false;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (
      (c >= 97 && c <= 122) ||
      (c >= 65 && c <= 90) ||
      (c >= 48 && c <= 57) ||
      c === 95 ||
      c === 46 ||
      c === 47 ||
      c === 58 ||
      c === 35 ||
      c === 64 ||
      c === 43 ||
      c === 61 ||
      c === 44 ||
      c === 45
    ) {
      continue;
    }
    return false;
  }
  return true;
}

/// One shell word: single quotes, with a quote inside closed and reopened.
function shellWord(text: string): string {
  if (isSafeShellWord(text)) return text;
  return text.includes("'") ? `'${text.replaceAll("'", "'\\''")}'` : `'${text}'`;
}

/// Words in `args`, with a "quoted path" or 'quoted path' kept as one (an app named
/// "cmux NIGHTLY 2.app" has a space).
function words(args: string): string[] {
  const out: string[] = [];
  const len = args.length;
  let i = 0;
  while (i < len) {
    while (i < len && isWsAt(args, i)) i += 1;
    if (i >= len) break;
    const c = args.charCodeAt(i);
    if (c === 34 /* " */ || c === 39 /* ' */) {
      const close = args.indexOf(c === 34 ? '"' : "'", i + 1);
      if (close >= 0) {
        out.push(args.slice(i + 1, close));
        i = close + 1;
        continue;
      }
    }
    const start = i;
    i += 1;
    while (i < len && !isWsAt(args, i)) i += 1;
    out.push(args.slice(start, i));
  }
  return out;
}

const VERBS = new Set(["undo", "status", "channel"]);
const FLAGS = new Set(["--dry-run", "--stop", "--extract"]);
const VALUE_FLAGS = new Set(["--app", "--from"]);

function isHashPrNumber(text: string): boolean {
  const len = text.length;
  if (len < 2 || text.charCodeAt(0) !== 35 /* # */) return false;
  for (let i = 1; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

/// The `cmux app try` command `/try ARGS` names, or undefined when ARGS is not one: a PR (`71655`,
/// `#71655`, `pr:71655`, a PR URL), a branch, a commit, `.` or `dir:PATH`, a share link, or
/// `undo`, `status`, `channel`; with `--app PATH` (another copy of cmux, running or not), `--from
/// APP`, `--dry-run`, `--stop` or `--extract`. A bare `/try` is `status`.
export function appTryCommand(args: string): string | undefined {
  const typed = words(args);
  if (typed.length === 0) return "cmux app try status";
  let flags = "";
  let target: string | undefined;
  for (let i = 0; i < typed.length; i += 1) {
    const word = typed[i]!;
    if (word.charCodeAt(0) === 45 /* - */) {
      if (FLAGS.has(word)) {
        flags += ` ${word}`;
      } else if (VALUE_FLAGS.has(word)) {
        const value = typed[++i];
        if (!value || value.charCodeAt(0) === 45) return undefined;
        flags += ` ${word} ${shellWord(value)}`;
      } else {
        return undefined;
      }
    } else if (target !== undefined) {
      return undefined;
    } else {
      target = word;
    }
  }
  if (target === undefined) return undefined;
  let spec = target;
  if (isHashPrNumber(target)) {
    spec = target.slice(1);
  } else if (target.length >= 4 && target.length <= 7) {
    const lower = target.toLowerCase();
    if (VERBS.has(lower)) spec = lower;
  }
  return flags ? `cmux app try ${shellWord(spec)}${flags}` : `cmux app try ${shellWord(spec)}`;
}

/// The prompt a typed `/try ARGS` sends to the chat's agent; undefined when ARGS names no try.
export function appTryPrompt(args: string): string | undefined {
  const command = appTryCommand(args);
  if (!command) return undefined;
  return `Run \`${command}\` on this Mac and tell me what it did, in a sentence or two (\`cmux app try undo\` puts back what it replaced).`;
}

/// A whole typed message that is `/try …`, as the prompt it sends; undefined for any other (and for
/// `/try` words that name no build, which go to the agent as typed).
export function appTryMessage(text: string): string | undefined {
  let start = 0;
  let end = text.length;
  while (start < end && isWsAt(text, start)) start += 1;
  while (end > start && isWsAt(text, end - 1)) end -= 1;
  if (
    end - start < 4 ||
    text.charCodeAt(start) !== 47 /* / */ ||
    (text.charCodeAt(start + 1) | 32) !== 116 /* t */ ||
    (text.charCodeAt(start + 2) | 32) !== 114 /* r */ ||
    (text.charCodeAt(start + 3) | 32) !== 121 /* y */
  ) {
    return undefined;
  }
  const after = start + 4;
  if (after === end) return appTryPrompt("");
  if (!isWsAt(text, after)) return undefined;
  let argStart = after + 1;
  while (argStart < end && isWsAt(text, argStart)) argStart += 1;
  return appTryPrompt(text.slice(argStart, end));
}
