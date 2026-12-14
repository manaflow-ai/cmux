/// The agent's slash commands (ACP `available_commands_update`) and the
/// composer's `/` menu over them: the menu opens while the caret ends a `/word`
/// at the prompt's start or after a space or line break, filters by that word,
/// and picking a command writes `/name ` over it so its arguments can follow.
/// Mid-prompt (text before the `/`) it lists only the commands that go to the
/// agent as text, as Codex and Claude Code desktop let a skill be named anywhere.

import { useRef } from "react";
import type { StringKey } from "./i18n";
import { intl } from "../../ui/intl";

export type SlashCommand = {
  name: string;
  description: string;
  /** A pane string that replaces `description`, for commands cmux owns. */
  descriptionKey?: StringKey;
  hint?: string;
  /** Where the command came from. Harness commands are the default for old snapshots. `saved`: one
   *  of the person's saved prompts (savedPrompts.ts), which a pick writes out as `body`. */
  source?: "agent" | "cmux" | "skill" | "prompt" | "saved" | "extension";
  /** A saved prompt's text. */
  body?: string;
  /** An extension's command (`cmux.composer.command/1`): the text its pick writes over the `/word`. */
  insert?: string;
  /** An extension's command: the extension's name, which the menu row shows as its source. */
  extension?: string;
  /** A row's icon (the cmux pack's name): cmux's built-in tools (toolMentions.ts). */
  icon?: string;
  /** A full-color picture drawn in place of `icon` (toolMentions.ts `image`). */
  image?: string;
  /** The row's name in place of `/name` and its source: cmux's built-in tools ("Computer Use"). */
  label?: string;
};

/// An extension's command: picking it writes its text, so it never runs or goes as `/name`.
export const insertsText = (command: SlashCommand): command is SlashCommand & { insert: string } =>
  command.source === "extension" && typeof command.insert === "string" && command.insert.length > 0;

/// One menu row: the command and the ranges of its name the query matched.
export type SlashMatch = { command: SlashCommand; ranges: [number, number][] };

/// The commands in an ACP `available_commands_update`, or undefined when the
/// update is something else. Names are taken without a leading `/`.
export function commandsFromUpdate(update: any): SlashCommand[] | undefined {
  if (update?.sessionUpdate !== "available_commands_update" || !Array.isArray(update.availableCommands))
    return undefined;
  const commands: SlashCommand[] = [];
  for (const entry of update.availableCommands) {
    // Harness commands, skills and prompts share this update, one picker and one
    // insertion path. A skill or prompt may carry `_meta.kind`, ACP's extension slot
    // (acpmux tags Claude's skills so, from its system/init `skills`). codex-acp names a
    // skill `$name` and passes `/$name` through to Codex as a skill mention, so only a
    // leading `/` is dropped.
    const name = typeof entry?.name === "string" ? entry.name.replace(/^\//, "").trim() : "";
    if (!name) continue;
    const hint = typeof entry.input?.hint === "string" && entry.input.hint.trim() ? entry.input.hint.trim() : undefined;
    commands.push({
      name,
      description: typeof entry.description === "string" ? entry.description : "",
      hint,
      source:
        name.startsWith("$") || entry?._meta?.kind === "skill" || entry?.kind === "skill" || entry?.source === "skill"
          ? "skill"
          : entry?._meta?.kind === "prompt" || entry?.kind === "prompt" || entry?.source === "prompt"
            ? "prompt"
            : "agent",
    });
  }
  return commands;
}

/// The name the prompt and the menu use: a Codex skill's without its `$` (codex-acp lists one as
/// `$name`). The person reads and types `/emil-color`; send writes `/$emil-color` back
/// (`withSkillDollars`), which Codex needs to take it as a skill.
export const shownName = (command: SlashCommand) => command.name.replace(/^\$(?=.)/, "");

/// The Codex skills of a command list by the name the prompt shows (`dollar`: `$emil-color` is
/// `emil-color`), and the names other commands have (`plain`), for the `$` the prompt adds and takes
/// away. Only names in the list count: a `/$source` or `/$5` someone typed is never taken for one.
export type SkillCatalog = { dollar: ReadonlySet<string>; plain: ReadonlySet<string> };

export function skillCatalog(commands: readonly SlashCommand[] | undefined): SkillCatalog {
  const dollar = new Set<string>();
  const plain = new Set<string>();
  for (const command of commands ?? [])
    if (command.name.length > 1 && command.name.startsWith("$")) dollar.add(command.name.slice(1));
    else plain.add(command.name);
  return { dollar, plain };
}

const catalogOf = (commands: readonly SlashCommand[] | SkillCatalog | undefined): SkillCatalog =>
  commands && !Array.isArray(commands) ? (commands as SkillCatalog) : skillCatalog(commands as SlashCommand[]);

// The reading of Markdown code that a prompt's send mapping, its display mapping and its skill
// highlights share, CommonMark's: the transcript's renderer reads a sent prompt's code with these
// same functions (Markdown.tsx `commonmark`), so a word is code in all of them or in none.

/// A fenced code block's opening line: up to three spaces, then three or more backticks with an info
/// string that holds no backtick, or three or more tildes with any. Undefined for any other line.
export function fenceOpening(line: string): { mark: string; info: string } | undefined {
  const found = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line);
  if (!found || (found[1]![0] === "`" && found[2]!.includes("`"))) return undefined;
  return { mark: found[1]!, info: found[2]! };
}

/// Whether `line` closes a fence opened by `mark`: up to three spaces, then at least as many of the
/// same character, then only spaces or tabs.
export function closesFence(line: string, mark: string): boolean {
  return new RegExp(`^ {0,3}${mark[0] === "`" ? "`" : "~"}{${mark.length},}[ \\t]*$`).test(line);
}

/// An inline code span (CommonMark): a backtick run, its content, and the next run of exactly as
/// many backticks. `inner` is the content's start and end.
export type CodeSpan = { start: number; end: number; inner: [number, number]; run: number };

/// A line that starts a block of its own, which no inline code span crosses (its paragraph ends
/// there): a blank line, a fence's opening line, a heading, a quote or a list item.
const BLOCK_START = /^ {0,3}(?:#{1,6}(?:[ \t]|$)|>|[-*+][ \t]|\d+[.)][ \t])/;

/// Where each line of `text` that ends a paragraph starts (`BLOCK_START`, a blank line, a fence's
/// opening line), in order: an inline code span never runs over one. One pass.
export function blockBreaks(text: string): number[] {
  const breaks: number[] = [];
  for (let at = 0; at <= text.length;) {
    const line = lineAt(text, at);
    const content = text.slice(at, line.end);
    if (at > 0 && (!content.trim() || BLOCK_START.test(content) || fenceOpening(content))) breaks.push(at);
    if (line.end >= text.length) break;
    at = line.next;
  }
  return breaks;
}

/// Whether a paragraph break (`blockBreaks`) starts a line in `from...to` (`to` included: a closing
/// run that opens such a line starts a block, not the span's end).
function breaksBetween(breaks: readonly number[], from: number, to: number): boolean {
  let low = 0;
  let high = breaks.length;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (breaks[middle]! <= from) low = middle + 1;
    else high = middle;
  }
  return low < breaks.length && breaks[low]! <= to;
}

/// The code span that opens at `at` (a backtick run's first backtick), or undefined when the run is
/// literal: no closing run of its length before its paragraph ends (`breaks`, `blockBreaks`).
/// `unclosed` remembers run lengths with no closer after `at` at all, so a text is never searched
/// twice for one.
export function codeSpanAt(
  text: string,
  at: number,
  unclosed: Set<number>,
  breaks: readonly number[] = [],
): CodeSpan | undefined {
  let open = at;
  while (text[open] === "`") open++;
  const run = open - at;
  if (unclosed.has(run)) return undefined;
  for (let from = open; ;) {
    const next = text.indexOf("`".repeat(run), from);
    if (next < 0) {
      unclosed.add(run);
      return undefined;
    }
    if (breaksBetween(breaks, open, next)) return undefined;
    let stop = next;
    while (text[stop] === "`") stop++;
    if (stop - next === run && text[next - 1] !== "`") return { start: at, end: stop, inner: [open, next], run };
    from = stop;
  }
}

/// The inline code spans of `text`, in order. `breaks`, the starts of the lines that end a paragraph,
/// defaults to `blockBreaks`; a caller that reads the text's containers gives its own (toolMentions.ts).
export function codeSpans(text: string, breaks?: readonly number[]): CodeSpan[] {
  const spans: CodeSpan[] = [];
  if (!text.includes("`")) return spans;
  const unclosed = new Set<number>();
  breaks ??= blockBreaks(text);
  for (let at = 0; at < text.length;) {
    if (text[at] !== "`") {
      at++;
      continue;
    }
    const span = codeSpanAt(text, at, unclosed, breaks);
    if (span) {
      spans.push(span);
      at = span.end;
    } else while (text[at] === "`") at++;
  }
  return spans;
}

/// A `/word` of a prompt in a command position: where it starts and ends in the text, the word
/// without its `/`, and whether it sits in Markdown code.
export type CommandWord = { start: number; end: number; word: string; code: boolean };

/// A `/word` inside a stretch of code, for `commandWords`' `inCode`.
const CODE_WORD = /(^|[\s\uFFFC`])\/([^\s\uFFFC`]+)(?=[\s\uFFFC`]|$)/g;

/// Where the line starting at `at` ends (before its `\n`, `\r\n` or `\r`), and where the next starts.
function lineAt(text: string, at: number): { end: number; next: number } {
  let end = at;
  while (end < text.length && text[end] !== "\n" && text[end] !== "\r") end++;
  const next = text[end] === "\r" && text[end + 1] === "\n" ? end + 2 : end + 1;
  return { end, next };
}

/// The `/word`s of `text` in a command position (the text's start, or after a space, a line break
/// or an attachment, running to the next), in order. Code (`fenceOpening` to `closesFence` or the
/// end, lines broken by `\n`, `\r\n` or `\r`; `codeSpanAt` spans) is never read; its words come only
/// with `inCode` (`code` true).
export function commandWords(text: string, inCode = false): CommandWord[] {
  const words: CommandWord[] = [];
  if (!text.includes("/")) return words;
  const codeWords = (from: number, to: number) => {
    if (!inCode || to <= from) return;
    for (const found of text.slice(from, to).matchAll(CODE_WORD)) {
      const start = from + found.index! + found[1]!.length;
      words.push({ start, end: start + found[2]!.length + 1, word: found[2]!, code: true });
    }
  };
  const unclosed = new Set<number>();
  const breaks = text.includes("`") ? blockBreaks(text) : [];
  const length = text.length;
  let at = 0;
  while (at < length) {
    const char = text[at]!;
    const lineStart = at === 0 || text[at - 1] === "\n" || text[at - 1] === "\r";
    if (lineStart && (char === " " || char === "`" || char === "~")) {
      const line = lineAt(text, at);
      const fence = fenceOpening(text.slice(at, line.end));
      if (fence) {
        let body = line.next;
        let close = body;
        while (close < length) {
          const next = lineAt(text, close);
          if (closesFence(text.slice(close, next.end), fence.mark)) break;
          close = next.next;
        }
        codeWords(Math.min(body, length), Math.min(close, length));
        at = close < length ? lineAt(text, close).end : length;
        continue;
      }
    }
    if (char === "`") {
      const span = codeSpanAt(text, at, unclosed, breaks);
      if (span) {
        codeWords(span.inner[0], span.inner[1]);
        at = span.end;
      } else while (text[at] === "`") at++;
      continue;
    }
    if (char === "/" && (at === 0 || isSlashBoundary(text[at - 1]))) {
      let end = at + 1;
      while (end < length && !isSlashBoundary(text[end]) && text[end] !== "`") end++;
      if (end > at + 1 && (end === length || isSlashBoundary(text[end])))
        words.push({ start: at, end, word: text.slice(at + 1, end), code: false });
      at = end;
      continue;
    }
    at++;
  }
  return words;
}

/// `text` with each `/word` outside code (`commandWords`) that `visit` rewrites replaced, the rest
/// as it is.
function mapCommandWords(text: string, visit: (word: string, start: number) => string | undefined): string {
  let out = "";
  let copied = 0;
  for (const { start, end, word } of commandWords(text)) {
    const written = visit(word, start);
    if (written === undefined) continue;
    out += text.slice(copied, start) + written;
    copied = end;
  }
  return copied ? out + text.slice(copied) : text;
}

/// Where `text`'s first word starts, as send reads the prompt: past spaces, line breaks and the
/// attachments placed in it (U+FFFC, an id, U+FFFC), which send takes out.
export function promptStart(text: string): number {
  let at = 0;
  while (at < text.length) {
    if (/\s/.test(text[at]!)) at++;
    else if (text[at] === "\uFFFC" && text.indexOf("\uFFFC", at + 1) > at) at = text.indexOf("\uFFFC", at + 1) + 1;
    else break;
  }
  return at;
}

/// The prompt as sent: each `/name` in a command position outside code that names a Codex skill
/// without its `$` is written `/$name`, as codex-acp needs. Only the prompt's first word can be
/// another command's: where a command also has the name without `$`, that word is the command's
/// unless the person picked the skill in this draft (`picked`, by shown name). Further on, only a
/// skill is read, so it always gets its `$`. Every other character stays.
export function withSkillDollars(
  text: string,
  commands: readonly SlashCommand[] | SkillCatalog | undefined,
  picked?: ReadonlySet<string>,
): string {
  const catalog = catalogOf(commands);
  if (!catalog.dollar.size) return text;
  const start = text.includes("/") ? promptStart(text) : 0;
  return mapCommandWords(text, (name, at) =>
    catalog.dollar.has(name) && (at !== start || !catalog.plain.has(name) || picked?.has(name))
      ? `/$${name}`
      : undefined,
  );
}

/// A sent prompt as the person reads it: each `/$name` outside code that names a Codex skill of the
/// list reads `/name`, as it was typed (`withSkillDollars` wrote the `$`). For display, copy and
/// putting the prompt back in a field only; the stored and sent text keep the `$`.
export function withoutSkillDollars(
  text: string,
  commands: readonly SlashCommand[] | SkillCatalog | undefined,
): string {
  if (!text.includes("/$")) return text;
  const catalog = catalogOf(commands);
  if (!catalog.dollar.size) return text;
  return mapCommandWords(text, (word) =>
    word.startsWith("$") && catalog.dollar.has(word.slice(1)) ? `/${word.slice(1)}` : undefined,
  );
}

/// The Codex skills a sent prompt names as `/$name` (outside code, in the list), by shown name: put
/// back in an editor without its `$`, the prompt goes out with them again even where a command
/// shares the name (`withSkillDollars` `picked`).
export function pickedSkillsOf(
  text: string,
  commands: readonly SlashCommand[] | SkillCatalog | undefined,
): Set<string> {
  const picked = new Set<string>();
  if (!text.includes("/$")) return picked;
  const catalog = catalogOf(commands);
  mapCommandWords(text, (word) => {
    if (word.startsWith("$") && catalog.dollar.has(word.slice(1))) picked.add(word.slice(1));
    return undefined;
  });
  return picked;
}

/// Whether `command` is the harness's own `/fast` (Claude Code lists it as "Toggle fast mode"). The
/// `/` menu draws it as ChatGPT does (Leo 2026-10-22): the bolt, the plain name Fast, and what
/// picking it does in the chat's current state (fastModeState).
export function isFastCommand(command: SlashCommand): boolean {
  return (command.source ?? "agent") === "agent" && command.name.toLowerCase() === "fast";
}

type FastOption = { id: string; name?: string; currentValue?: string; options: { value: string }[] };

/// The chat's fast mode, from its config options as the model menu reads them (ComposerPickers.tsx):
/// Claude Code's `fast-mode`, or an option named for it. Undefined when the session reports none or
/// no current value.
export function fastModeState(options: readonly FastOption[] | undefined): "on" | "off" | undefined {
  const option = options?.find((entry) => entry.id === "fast-mode" || /fast[ _-]?mode/i.test(entry.name ?? ""));
  if (!option || option.currentValue === undefined) return undefined;
  const off =
    option.options.find((choice) => /^(off|false|disabled)$/i.test(choice.value))?.value ?? option.options[0]?.value;
  return option.currentValue === off ? "off" : "on";
}

/// The `/word` the caret ends: `query` is what follows the `/`, `length` counts from the `/` to the
/// caret, and `leading` says the word starts the prompt as send reads it (attachments placed
/// before it and blank lines or spaces do not count: send takes them out and trims).
export type SlashTrigger = { query: string; length: number; leading: boolean; mark?: "$" };

/// Longer words are never commands; the trigger and the token colour read no further back.
export const SLASH_WORD_MAX = 256;

/// What ends a command word: whitespace (a line break too) or an attachment placed in the text,
/// which the editor reads as U+FFFC.
export const isSlashBoundary = (char: string | undefined) => char === "\uFFFC" || (!!char && /\s/.test(char));

/// The `/word` ending at the caret, from `before`, the text before the caret in its block (only its
/// last SLASH_WORD_MAX + 1 characters are read), or undefined. The `/` starts the block or follows
/// whitespace: one inside a word or a path (`src/app`, `http://x/y`) opens nothing. `lead`: where in
/// `before` the prompt's first word starts (composer/slashTokens.ts promptLead), undefined when not
/// in it. Mid-prompt a second `/` makes the word a path (`/usr/local`), not a command.
/// A `$word` (Codex's skill mark, Lucas 2026-11-21: "a lot of codex people are used to that") opens
/// the same menu wherever it sits, with only the rows that go as text: never leading, so `$5` with
/// nothing to offer opens nothing.
export function slashTrigger(before: string, lead: number | undefined): SlashTrigger | undefined {
  let start = before.length;
  const floor = Math.max(0, before.length - SLASH_WORD_MAX - 1);
  while (start > floor && !isSlashBoundary(before[start - 1])) start--;
  // A word that fills the whole window is longer than any command.
  const mark = before[start];
  if ((mark !== "/" && mark !== "$") || before.length - start > SLASH_WORD_MAX) return undefined;
  const query = before.slice(start + 1);
  if (mark === "$")
    return query.includes("$") ? undefined : { query, length: query.length + 1, leading: false, mark: "$" };
  const leading = start === lead;
  if (!leading && query.includes("/")) return undefined;
  return { query, length: query.length + 1, leading };
}

/// Whether the agent reads `command` wherever it sits in the prompt: a skill or a prompt. Claude
/// Code and Codex run their built-in commands (`/compact`, `/init`, `/review`) only from the prompt's
/// start, and cmux runs its own only there (Composer `send`). acpmux tags Claude's skills and
/// codex-acp names Codex's `$name` (commandsFromUpdate), so an untagged command of the agent's is a
/// built-in or a command that runs only at the start; for another harness the list cannot tell a
/// skill from a built-in. So every untagged command stays start-of-prompt only.
export const goesAsText = (command: SlashCommand) => command.source === "skill" || command.source === "prompt";

/// The menu's order (Lucas 2026-11-25): the skills and prompts first, A to Z by the name the menu
/// shows, then every other command in its own order.
export function skillsFirst(commands: readonly SlashCommand[]): SlashCommand[] {
  const skills = commands.filter((command) => command.source === "skill" || command.source === "prompt");
  if (skills.length === 0) return [...commands];
  const byName = intl.Collator(undefined, { sensitivity: "base", numeric: true });
  skills.sort((a, b) => byName.compare(shownName(a), shownName(b)));
  return [...skills, ...commands.filter((command) => command.source !== "skill" && command.source !== "prompt")];
}

/// The menu's rows for `trigger`: every command at the prompt's start, the ones that go as text
/// (and an extension's, which write their text) mid-prompt.
export function slashMatches(commands: readonly SlashCommand[], trigger: SlashTrigger): SlashMatch[] {
  // A saved prompt is written out where it is picked, so it is offered mid-prompt too.
  return trigger.leading
    ? matchCommands([...commands], trigger.query)
    : matchCommands(
        commands.filter((command) => goesAsText(command) || insertsText(command) || command.source === "saved"),
        trigger.query,
        false,
      );
}

/// Whether Return picks `match`, the menu's highlighted row, for `query` (the typed word without its
/// `/`). A listed row is always highlighted, and Return takes it as Tab does (Leo, 2026-11-20: "i
/// click enter and it should do it"); Esc closes the list and leaves the word as typed. Only the
/// row's name in full, for a command that takes no arguments, is sent as typed: Return runs it. A
/// `$word` (`mark` "$") is picked only once the arrows chose its row (`arrowed`). The chat and New
/// Tab both decide by this.
export function returnPicks(
  match: SlashMatch | undefined,
  query: string,
  arrowed = false,
  mark?: SlashTrigger["mark"],
): boolean {
  if (!match) return false;
  // A `$word` is as often a price or a shell variable (`$5`, `echo $BROWSER`) as Codex's skill mark:
  // Return picks a row only once the arrows chose it (Tab still picks), else it is the person's text.
  if (mark === "$") return arrowed;
  const name = shownName(match.command);
  const typed = query.replace(/^\$/, "");
  // An extension's command is only its text: Return on its whole name writes the text, never sends it.
  // A saved prompt typed in full is picked too: `/standup` alone means its text, never the word.
  if ((insertsText(match.command) || match.command.source === "saved") && name === typed) return true;
  return !(name === typed && (!match.command.hint || match.command.source === "cmux"));
}

/// The names a `/name` word is a command by: `anywhere` mid-prompt, `leading` at the prompt's start.
/// `descriptions`: each skill's and prompt's description by name, which its word shows on hover.
export type SlashNames = {
  leading: ReadonlySet<string>;
  anywhere: ReadonlySet<string>;
  descriptions?: ReadonlyMap<string, string>;
};

export function slashNames(commands: readonly SlashCommand[] | undefined): SlashNames {
  // An extension's command never stays in the prompt as `/name` (its pick writes its text): no blue.
  const list = (commands ?? []).filter((command) => !insertsText(command));
  // A `$` skill by the name the prompt shows (`/emil-color`) and by its own (`/$emil-color`).
  const names = (each: readonly SlashCommand[]) => each.flatMap((command) => [command.name, shownName(command)]);
  const descriptions = new Map<string, string>();
  for (const command of list.filter(goesAsText)) {
    const description = command.description.trim();
    if (!description) continue;
    descriptions.set(command.name, description);
    descriptions.set(shownName(command), description);
  }
  return { leading: new Set(names(list)), anywhere: new Set(names(list.filter(goesAsText))), descriptions };
}

/// `slashNames` kept while the list's names and kinds are the same: a chat's snapshot rebuilds its
/// list on every update, and the prompt recolours only when the names change.
export function useSlashNames(commands: readonly SlashCommand[] | undefined): SlashNames {
  const key = (commands ?? [])
    .map(
      (command) =>
        `${goesAsText(command) ? "a" : "c"}${command.name}\u0000${goesAsText(command) ? command.description : ""}`,
    )
    .join("\n");
  const kept = useRef<{ key: string; names: SlashNames }>(undefined);
  if (kept.current?.key !== key) kept.current = { key, names: slashNames(commands) };
  return kept.current.names;
}

/// Whether `text` uses a command where the field draws one blue (`slashTokens`): its first word by
/// any command's name, a skill or saved prompt anywhere outside code.
export function usesCommand(text: string, names: SlashNames): boolean {
  if (!names.leading.size) return false;
  const lead = promptStart(text);
  return commandWords(text).some(
    ({ start, word }) => names.anywhere.has(word) || (start === lead && names.leading.has(word)),
  );
}

/// The command words in `text`, one text block: each `/name` that starts the block or follows a
/// boundary and runs to the next, whose name `names` allows there. `lead`: where the prompt's first
/// word starts in `text`, where every command counts. `from`/`to` limit the scan to the words
/// touching that span; a word cut by the text's start or end (`cutStart`/`cutEnd`) is not read.
export function slashTokens(
  text: string,
  names: SlashNames,
  {
    lead,
    from = 0,
    to = text.length,
    cutStart = false,
    cutEnd = false,
  }: { lead?: number; from?: number; to?: number; cutStart?: boolean; cutEnd?: boolean } = {},
): { from: number; to: number; tokens: [number, number][] } {
  let left = Math.max(0, Math.min(from, text.length));
  while (left > 0 && !isSlashBoundary(text[left - 1])) left--;
  let right = Math.max(left, Math.min(to, text.length));
  while (right < text.length && !isSlashBoundary(text[right])) right++;
  const tokens: [number, number][] = [];
  for (let start = left; start < right;) {
    if (isSlashBoundary(text[start])) {
      start++;
      continue;
    }
    let end = start;
    while (end < right && !isSlashBoundary(text[end])) end++;
    const cut = (start === 0 && cutStart) || (end === text.length && cutEnd);
    if (!cut && text[start] === "/" && end - start <= SLASH_WORD_MAX) {
      const name = text.slice(start + 1, end);
      if (name && (names.anywhere.has(name) || (start === lead && names.leading.has(name)))) tokens.push([start, end]);
    }
    start = end;
  }
  return { from: left, to: right, tokens };
}

/// Commands matching `query`, best first: a name prefix, then a word start
/// inside the name, then any in-order subsequence; ties keep the agent's order. Names are read as
/// the menu shows them (`shownName`, a Codex skill without its `$`), and the ranges index that name;
/// a `$` typed first is skipped too.
/// The name typed in full ranks first (`/emil` lists `emil` above `emil-color`). `scattered` false
/// leaves out the in-order subsequences: mid-prompt, `/dev` or `/s` is far more often a path or a
/// word than a command spelled in scattered letters.
export function matchCommands(commands: SlashCommand[], query: string, scattered = true): SlashMatch[] {
  const needle = query.replace(/^\$/, "").toLowerCase();
  const scored: { match: SlashMatch; score: number; index: number }[] = [];
  commands.forEach((command, index) => {
    const name = shownName(command).toLowerCase();
    if (!needle) return scored.push({ match: { command, ranges: [] }, score: 0, index });
    if (name.startsWith(needle))
      return scored.push({ match: { command, ranges: [[0, needle.length]] }, score: name === needle ? -1 : 0, index });
    const word = wordStart(name, needle);
    if (word >= 0) return scored.push({ match: { command, ranges: [[word, word + needle.length]] }, score: 1, index });
    const ranges = scattered ? subsequence(name, needle) : undefined;
    if (ranges) scored.push({ match: { command, ranges }, score: 2, index });
  });
  return scored.sort((a, b) => a.score - b.score || a.index - b.index).map((entry) => entry.match);
}

/// Where `needle` starts a word of `name` after a `-`, `_`, `:`, `.` or `$`
/// (some agents list skills as `$name`), or -1.
function wordStart(name: string, needle: string): number {
  for (let at = name.indexOf(needle, 1); at > 0; at = name.indexOf(needle, at + 1)) {
    if ("-_:.$".includes(name[at - 1])) return at;
  }
  return -1;
}

/// `needle`'s characters in order within `name`, merged into ranges, or undefined.
function subsequence(name: string, needle: string): [number, number][] | undefined {
  const ranges: [number, number][] = [];
  let from = 0;
  for (const char of needle) {
    const at = name.indexOf(char, from);
    if (at < 0) return undefined;
    const last = ranges[ranges.length - 1];
    if (last && last[1] === at) last[1] = at + 1;
    else ranges.push([at, at + 1]);
    from = at + 1;
  }
  return ranges;
}

/// What picking `name` writes over `trigger`'s `/word`: `back` characters before the caret and
/// `forward` after it (the rest of the word and one space or tab) become `text`, `/name `. What
/// came before and after stays; a line break or attachment after the word is kept. `cut`: `after`
/// stops short of the block's end. A rest of the word that runs past it is left whole, never cut
/// (nor split between the halves of a surrogate pair). With `insert` (an extension's command) the
/// word becomes that text as it is, and the space after the word stays.
export function commandSplice(
  after: string,
  trigger: SlashTrigger,
  name: string,
  cut = false,
  insert?: string,
): { back: number; forward: number; text: string } {
  const word = /^[^\s\uFFFC]*/.exec(after)?.[0] ?? "";
  if (word.length === after.length && cut) return { back: trigger.length, forward: 0, text: insert ?? `/${name} ` };
  // A row that writes its own text (a tool's `@browser-use `) keeps the punctuation that ends the word
  // (`/brow|.` keeps the sentence's period).
  if (insert !== undefined)
    return { back: trigger.length, forward: word.replace(/[.,;:!?)\]"'\u201D\u2019]+$/, "").length, text: insert };
  const forward = word.length + (/^[ \t]/.test(after.slice(word.length)) ? 1 : 0);
  return { back: trigger.length, forward, text: `/${name} ` };
}

/// The prompt after picking `command` with no editor to edit in place: `/name ` replacing a
/// leading `/word`, or an extension's text.
export function applyCommand(text: string, caret: number, command: SlashCommand): { text: string; caret: number } {
  if (insertsText(command)) {
    const rest = text.slice(caret).replace(/^\S*/, "");
    return { text: command.insert + rest, caret: command.insert.length };
  }
  const inserted = `/${shownName(command)} `;
  const rest = text.slice(caret).replace(/^\S*\s?/, "");
  return { text: inserted + rest, caret: inserted.length };
}
