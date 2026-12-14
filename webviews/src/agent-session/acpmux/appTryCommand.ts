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

/// One shell word: single quotes, with a quote inside closed and reopened.
function shellWord(text: string): string {
  return /^[A-Za-z0-9_./:#@+=,-]+$/.test(text) ? text : `'${text.replaceAll("'", "'\\''")}'`;
}

/// Words in `args`, with a "quoted path" or 'quoted path' kept as one (an app named
/// "cmux NIGHTLY 2.app" has a space).
function words(args: string): string[] | undefined {
  const out: string[] = [];
  const pattern = /"([^"]*)"|'([^']*)'|(\S+)/g;
  for (const match of args.matchAll(pattern)) out.push(match[1] ?? match[2] ?? match[3]!);
  return args.replace(pattern, "").trim() ? undefined : out;
}

const VERBS = new Set(["undo", "status", "channel"]);
const FLAGS = new Set(["--dry-run", "--stop", "--extract"]);
const VALUE_FLAGS = new Set(["--app", "--from"]);

/// The `cmux app try` command `/try ARGS` names, or undefined when ARGS is not one: a PR (`71655`,
/// `#71655`, `pr:71655`, a PR URL), a branch, a commit, `.` or `dir:PATH`, a share link, or
/// `undo`, `status`, `channel`; with `--app PATH` (another copy of cmux, running or not), `--from
/// APP`, `--dry-run`, `--stop` or `--extract`. A bare `/try` is `status`.
export function appTryCommand(args: string): string | undefined {
  const typed = words(args.trim());
  if (!typed) return undefined;
  if (typed.length === 0) return "cmux app try status";
  const out: string[] = [];
  let target: string | undefined;
  for (let i = 0; i < typed.length; i++) {
    const word = typed[i]!;
    if (FLAGS.has(word)) out.push(word);
    else if (VALUE_FLAGS.has(word)) {
      const value = typed[++i];
      if (!value || value.startsWith("-")) return undefined;
      out.push(word, shellWord(value));
    } else if (word.startsWith("-") || target !== undefined) return undefined;
    else target = word;
  }
  if (target === undefined) return undefined;
  const lower = target.toLowerCase();
  const spec = VERBS.has(lower) ? lower : /^#\d+$/.test(target) ? target.slice(1) : target;
  return ["cmux app try", shellWord(spec), ...out].join(" ");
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
  const match = /^\/try(?:\s+([\s\S]*))?$/i.exec(text.trim());
  return match ? appTryPrompt(match[1] ?? "") : undefined;
}
