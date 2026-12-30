// A command substitution runs work; it is never an environment prefix to cut halfway through.
// The send parser already keeps quotes, escapes and nested substitutions whole. Reuse that lexer
// to name the work in a complex command, leaving the exact shell line in its tooltip and output.
import { shellCommands, type ShellCommand } from "../conversation/acpmuxSends";

const ASSIGNMENT = /^[A-Za-z_]\w*=/;
const PLAIN_OPERAND_RE = /^[\w.+-]+$/;
const SUBSHELL_RE = /\$\(|`/;
const LEADING_KEYWORDS = new Set(["!", "until", "while", "if", "elif", "then", "else", "do", "{", "time"]);
const CLOSING_KEYWORDS = new Set(["done", "fi", "esac", "}"]);
const QUIET = new Set(["[", "[[", "test", "sleep", "echo", "printf", "true", "false", ":"]);
/// The most operations named; a longer line ends in an ellipsis, its whole text in the tooltip.
const MAX_LABELS = 3;

/// The program and its leading plain operands, without options, paths or shell expansions. This
/// names the operation (`cmux-ci run`), rather than exposing its long flags and interpolation.
function operation(command: ShellCommand): string | undefined {
  const words = command.words;
  let at = 0;
  // Shell grammar is not work: `until`, `do`, `then` lead the command that runs, and `done` or
  // `fi` close one.
  while (at < words.length && words[at]!.literal && LEADING_KEYWORDS.has(words[at]!.text)) at += 1;
  if (words[at]?.text === "env" && !words[at + 1]?.text.startsWith("-")) at += 1;
  while (at < words.length && ASSIGNMENT.test(words[at]!.text)) at += 1;
  const program = words[at];
  if (!program) return undefined;
  // A test (`[ -z "$(pgrep x)" ]`), a pause or a note to the log does nothing worth naming; the
  // work in its substitutions is still named. One that writes a file is named, as all writes are.
  // The lexer reads `[` as a glob, so a test's `[` or `[[` is never literal; it is still a test.
  const test = program.text === "[" || program.text === "[[";
  if ((program.literal || test) && !command.writes && (CLOSING_KEYWORDS.has(program.text) || QUIET.has(program.text)))
    return undefined;
  if (!program.literal) return "…"; // an expanded program is not known from the command line
  const slash = program.text.lastIndexOf("/");
  const names = [slash < 0 ? program.text : program.text.slice(slash + 1)];
  for (let i = at + 1; i < words.length; i++) {
    const word = words[i]!;
    if (!word.literal || !PLAIN_OPERAND_RE.test(word.text) || word.text.startsWith("-")) break;
    names.push(word.text);
  }
  return names.join(" ");
}

function isPlainExport(words: ShellCommand["words"]): boolean {
  if (words[0]?.text !== "export") return false;
  for (let i = 1; i < words.length; i++) {
    if (!ASSIGNMENT.test(words[i]!.text)) return false;
  }
  return true;
}

/// A shell line with actual command substitutions, in words: `SHA=$(git rev-parse HEAD);
/// cmux-ci run --ref $SHA …` is `git rev-parse HEAD · cmux-ci run`. A substitution is executed
/// work, so it stays named alongside the outer command; a quoted or escaped `$(` is just text.
/// Undefined for ordinary commands: they keep their existing descriptive labels.
export function commandWorkLabel(text: string): string | undefined {
  if (!SUBSHELL_RE.test(text)) return undefined;
  const commands = shellCommands(text);
  let hasRuns = false;
  for (const command of commands) {
    if (command.runs?.length) {
      hasRuns = true;
      break;
    }
  }
  if (!hasRuns) return undefined;
  const pending: (ShellCommand | string)[] = [];
  for (let i = commands.length - 1; i >= 0; i--) pending.push(commands[i]!);
  const seen = new Set<string>();
  const named: string[] = [];
  while (pending.length) {
    const command = pending.pop()!;
    if (typeof command === "string") {
      if (!seen.has(command)) {
        seen.add(command);
        named.push(command);
      }
      continue;
    }
    const words = command.words;
    const plainSetup =
      !command.writes && ((words[0]?.text === "cd" && words.length === 2 && words[1]!.literal) || isPlainExport(words));
    const label = plainSetup ? undefined : operation(command);
    // A redirect with no program still writes a file; retain the full line rather than hiding
    // that work behind the title of its substitution.
    if (!label && command.writes) return text;
    if (label) pending.push(label);
    // Stack order puts each substitution before the command that consumes its answer. Iterative,
    // so deeply nested shell input does not grow the JavaScript call stack.
    const runs = command.runs;
    if (runs) {
      for (let i = runs.length - 1; i >= 0; i--) {
        const nested = shellCommands(runs[i]!);
        for (let j = nested.length - 1; j >= 0; j--) pending.push(nested[j]!);
      }
    }
  }
  // Each operation once, the first few: a loop that runs `pgrep` and `head` every 15 seconds is not
  // a list of every word it typed (Leo, 2026-11-21, on a tray row reading "pgrep · head · ps · until ·
  // do sleep 15 · done · sleep 70 · echo me…").
  if (!named.length) return undefined;
  return named.length > MAX_LABELS ? `${named.slice(0, MAX_LABELS).join(" · ")} …` : named.join(" · ");
}
