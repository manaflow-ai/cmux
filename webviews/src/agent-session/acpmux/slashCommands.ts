/// The agent's slash commands (ACP `available_commands_update`) and the composer's `/` menu over them.
/// It opens while the caret ends a `/word` at the prompt's start or after a space or line break, filters by
/// that word, and a pick writes `/name ` over it. Mid-prompt it lists only commands that go as text,
/// so a skill can be named anywhere, as in Codex and Claude Code desktop.

import { useLayoutEffect, useState } from "react";
import type { StringKey } from "./i18n";
import { intl } from "../../ui/intl";

export type SlashCommand = {
  name: string;
  description: string;
  /** A pane string replacing `description`, for commands cmux owns. */
  descriptionKey?: StringKey;
  hint?: string;
  /** A Codex skill sharing its visible name with a native command. Keep its $ when picked. */
  explicitSkill?: boolean;
  /** Where the command came from; harness commands are the default for old snapshots. `saved`: a saved prompt (savedPrompts.ts), which a pick writes out as `body`. */
  source?: "agent" | "cmux" | "skill" | "prompt" | "saved" | "extension";
  /** A saved prompt's text. */
  body?: string;
  /** An extension's command (`cmux.composer.command/1`): the text a pick writes over the `/word`. */
  insert?: string;
  /** An extension's command: its extension's name, shown as the row's source. */
  extension?: string;
  /** A row's icon (cmux pack name) for cmux's built-in tools (toolMentions.ts). */
  icon?: string;
  /** A full-color picture drawn instead of `icon` (toolMentions.ts `image`). */
  image?: string;
  /** The row's name in place of `/name` and its source: cmux's built-in tools ("Computer Use"). */
  label?: string;
};

/// An extension's command: a pick writes its text, so it never runs or goes as `/name`.
export const insertsText = (command: SlashCommand): command is SlashCommand & { insert: string } =>
  command.source === "extension" && typeof command.insert === "string" && command.insert.length > 0;

export type SlashMatch = { command: SlashCommand; ranges: [number, number][] };

/// The commands in an ACP `available_commands_update`, or undefined for any other update. Names drop a leading `/`.
export function commandsFromUpdate(update: any): SlashCommand[] | undefined {
  if (update?.sessionUpdate !== "available_commands_update" || !Array.isArray(update.availableCommands))
    return undefined;
  const commands: SlashCommand[] = [];
  for (const entry of update.availableCommands) {
    // Harness commands, skills and prompts share one update, picker and insertion path. A skill or prompt may carry `_meta.kind` (ACP's extension slot; acpmux tags Claude's skills from system/init `skills`). codex-acp names a skill `$name` and passes `/$name` to Codex as a skill mention, so only a leading `/` is dropped.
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

/// The name the prompt and menu use: a Codex skill without its `$` (codex-acp lists `$name`). The person types `/emil-color`; send writes `/$emil-color` (`withSkillDollars`), which Codex needs to take it as a skill.
export const shownName = (command: SlashCommand) => command.name.replace(/^\$(?=.)/, "");

export const pickedName = (command: SlashCommand) => (command.explicitSkill ? command.name : shownName(command));

/// Chat and New Tab both remember skill picks for a draft. A native pick supersedes an earlier skill.
export function noteCommandPick(picked: Set<string>, command: SlashCommand): void {
  if (command.name.startsWith("$") && command.name.length > 1) {
    if (!command.explicitSkill) picked.add(shownName(command));
  } else if (!command.source || command.source === "agent") picked.delete(command.name);
}

/// Codex skills by the name the prompt shows (`dollar`: `emil-color` for `$emil-color`) and other commands' names (`plain`), for adding and removing the `$`. Only listed names count: a typed `/$source` or `/$5` is never one.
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

// The CommonMark reading of code shared by a prompt's send mapping, display mapping and skill highlights. The transcript renderer uses these same functions (Markdown.tsx `commonmark`), so a word is code in all or none.

/// A fenced code block's opening line: up to three spaces, then three or more backticks (info string without backtick) or tildes (any info). Undefined otherwise.
const FENCE_OPEN_RE = /^ {0,3}(`{3,}|~{3,})(.*)$/;

export function fenceOpening(line: string): { mark: string; info: string } | undefined {
  const len = line.length;
  if (len < 3) return undefined;
  let i = 0;
  while (i < 3 && i < len && line.charCodeAt(i) === 32) i += 1;
  const ch = line.charCodeAt(i);
  if (ch !== 96 && ch !== 126) return undefined;
  const found = FENCE_OPEN_RE.exec(line);
  if (!found || (ch === 96 && found[2]!.indexOf("`") >= 0)) return undefined;
  return { mark: found[1]!, info: found[2]! };
}

/// Whether `line` closes a fence opened by `mark`: up to three spaces, at least as many of the same character, then only spaces or tabs.
export function closesFence(line: string, mark: string): boolean {
  const len = line.length;
  const needed = mark.length;
  if (len < needed) return false;
  let i = 0;
  while (i < 3 && i < len && line.charCodeAt(i) === 32) i += 1;
  const target = mark.charCodeAt(0) === 96 ? 96 : 126;
  const start = i;
  while (i < len && line.charCodeAt(i) === target) i += 1;
  if (i - start < needed) return false;
  while (i < len) {
    const c = line.charCodeAt(i);
    if (c !== 32 && c !== 9) return false;
    i += 1;
  }
  return true;
}

/// An inline code span (CommonMark): a backtick run, its content, and the next run of exactly as many backticks. `inner` is the content's start and end.
export type CodeSpan = { start: number; end: number; inner: [number, number]; run: number };

/// A line that starts its own block, which no inline code span crosses: a blank line, fence opening, heading, quote or list item.
const BLOCK_START = /^ {0,3}(?:#{1,6}(?:[ \t]|$)|>|[-*+][ \t]|\d+[.)][ \t])/;

/// Starts of lines that end a paragraph (`BLOCK_START`, blank line, fence opening), in order; no inline code span crosses one. One pass.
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

/// Whether a paragraph break (`blockBreaks`) starts a line in `from...to`, `to` included: a closing run opening such a line starts a block, not the span's end.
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

/// The code span opening at `at` (a backtick run's first backtick), or undefined when the run is literal: no closing run of its length before the paragraph ends (`breaks`, `blockBreaks`). `unclosed` remembers run lengths with no closer after `at`, so no text is searched twice.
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

/// The inline code spans of `text`, in order. `breaks` (starts of paragraph-ending lines) defaults to `blockBreaks`; a caller reading containers passes its own (toolMentions.ts).
const EMPTY_BREAKS: readonly number[] = [];

export function codeSpans(text: string, breaks?: readonly number[]): CodeSpan[] {
  const spans: CodeSpan[] = [];
  let at = text.indexOf("`");
  if (at < 0) return spans;
  const unclosed = new Set<number>();
  breaks ??= text.includes("\n") || text.includes("\r") ? blockBreaks(text) : EMPTY_BREAKS;
  while (at >= 0 && at < text.length) {
    const span = codeSpanAt(text, at, unclosed, breaks);
    if (span) {
      spans.push(span);
      at = text.indexOf("`", span.end);
    } else {
      while (at < text.length && text.charCodeAt(at) === 96) at += 1;
      at = text.indexOf("`", at);
    }
  }
  return spans;
}

/// A `/word` in a command position: its start and end in the text, the word without `/`, and whether it sits in Markdown code.
export type CommandWord = { start: number; end: number; word: string; code: boolean };

/// A `/word` inside code, for `commandWords`' `inCode`.
const CODE_WORD = /(^|[\s\uFFFC`])\/([^\s\uFFFC`]+)(?=[\s\uFFFC`]|$)/g;

/// Where the line at `at` ends (before `\n`, `\r\n` or `\r`) and where the next starts.
function lineAt(text: string, at: number): { end: number; next: number } {
  let end = at;
  while (end < text.length && text[end] !== "\n" && text[end] !== "\r") end++;
  const next = text[end] === "\r" && text[end + 1] === "\n" ? end + 2 : end + 1;
  return { end, next };
}

/// The `/word`s of `text` in a command position (text start, or after a space, line break or attachment), in order. Code (`fenceOpening` to `closesFence` or the end; `codeSpanAt` spans; lines split by `\n`, `\r\n`, `\r`) is skipped unless `inCode` (`code` true).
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

/// `text` with each `/word` outside code (`commandWords`) replaced where `visit` rewrites it.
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

/// Where `text`'s first word starts as send reads it: past spaces, line breaks and attachments (U+FFFC, an id, U+FFFC), which send removes.
export function promptStart(text: string): number {
  let at = 0;
  while (at < text.length) {
    if (/\s/.test(text[at]!)) at++;
    else if (text[at] === "\uFFFC" && text.indexOf("\uFFFC", at + 1) > at) at = text.indexOf("\uFFFC", at + 1) + 1;
    else break;
  }
  return at;
}

/// The prompt as sent: each `/name` in a command position outside code that names a Codex skill without its `$` becomes `/$name`, as codex-acp needs. Only the first word can be another command's: if a command shares the name, that word is the command's unless the skill was picked in this draft (`picked`, by shown name). Later words only read skills, so they always get `$`.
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

/// A sent prompt as the person reads it: each `/$name` outside code naming a listed Codex skill becomes `/name` (`withSkillDollars` added the `$`). For display, copy and refilling a field only; stored and sent text keep the `$`.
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

/// The Codex skills a sent prompt names as `/$name` (outside code, listed), by shown name: refilled into an editor without `$`, the prompt still goes out with them even where a command shares the name (`withSkillDollars` `picked`).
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

/// Whether `command` is the harness's own `/fast` (Claude Code: "Toggle fast mode"). The menu draws it as ChatGPT does (Leo 2026-10-22): the bolt, the name Fast, and what a pick does in the chat's current state (fastModeState).
export function isFastCommand(command: SlashCommand): boolean {
  return (command.source ?? "agent") === "agent" && command.name.toLowerCase() === "fast";
}

type FastOption = { id: string; name?: string; currentValue?: string; options: { value: string }[] };

/// The chat's fast mode from its config options, as the model menu reads them (ComposerPickers.tsx): Claude Code's `fast-mode` or an option named for it. Undefined when absent or without a current value.
export function fastModeState(options: readonly FastOption[] | undefined): "on" | "off" | undefined {
  const option = options?.find((entry) => entry.id === "fast-mode" || /fast[ _-]?mode/i.test(entry.name ?? ""));
  if (!option || option.currentValue === undefined) return undefined;
  const off =
    option.options.find((choice) => /^(off|false|disabled)$/i.test(choice.value))?.value ?? option.options[0]?.value;
  return option.currentValue === off ? "off" : "on";
}

/// The `/word` the caret ends: `query` follows the `/`, `length` counts from the `/` to the caret, `leading` says the word starts the prompt as send reads it (leading attachments, blank lines and spaces are removed or trimmed).
export type SlashTrigger = { query: string; length: number; leading: boolean; mark?: "$" };

/// Longer words are never commands; the trigger and token colour read no further back.
export const SLASH_WORD_MAX = 256;

/// What ends a command word: whitespace (line break too) or an attachment, which the editor reads as U+FFFC.
export const isSlashBoundary = (char: string | undefined) => char === "\uFFFC" || (!!char && /\s/.test(char));

/// The `/word` ending at the caret, from `before` (text before the caret in its block; only the last SLASH_WORD_MAX + 1 characters are read), or undefined. The `/` must start the block or follow whitespace: `src/app`, `http://x/y` open nothing. `lead`: where the prompt's first word starts in `before` (composer/slashTokens.ts promptLead), undefined if not in it. Mid-prompt a second `/` makes a path (`/usr/local`).
/// A `$word` (Codex's skill mark, Lucas 2026-11-21: "a lot of codex people are used to that") opens the same menu anywhere, with only text rows; never leading, so `$5` offers nothing.
export function slashTrigger(before: string, lead: number | undefined): SlashTrigger | undefined {
  let start = before.length;
  const floor = Math.max(0, before.length - SLASH_WORD_MAX - 1);
  while (start > floor && !isSlashBoundary(before[start - 1])) start--;
  // A word filling the whole window is longer than any command.
  const mark = before[start];
  if ((mark !== "/" && mark !== "$") || before.length - start > SLASH_WORD_MAX) return undefined;
  const query = before.slice(start + 1);
  if (mark === "$")
    return query.includes("$") ? undefined : { query, length: query.length + 1, leading: false, mark: "$" };
  const leading = start === lead;
  if (!leading && query.includes("/")) return undefined;
  return { query, length: query.length + 1, leading };
}

/// Whether the agent reads `command` anywhere in the prompt: a skill or prompt. Claude Code and Codex run built-ins (`/compact`, `/init`, `/review`) only at the prompt's start, and cmux runs its own only there (Composer `send`). acpmux tags Claude's skills and codex-acp names Codex's `$name` (commandsFromUpdate); for other harnesses the list can't tell a skill from a built-in, so every untagged command stays start-only.
export const goesAsText = (command: SlashCommand) => command.source === "skill" || command.source === "prompt";

/// The menu's order (Lucas 2026-11-25): skills and prompts first, A to Z by shown name, then other commands in their own order.
export function skillsFirst(commands: readonly SlashCommand[]): SlashCommand[] {
  const skills = commands.filter((command) => command.source === "skill" || command.source === "prompt");
  if (skills.length === 0) return [...commands];
  const byName = intl.Collator(undefined, { sensitivity: "base", numeric: true });
  skills.sort((a, b) => byName.compare(shownName(a), shownName(b)));
  // A leading /goal already sends the native command. Keep its skill next to it as /$goal,
  // in the same alphabetical slot, leaving unrelated skills and harness order alone.
  const others = commands.filter((command) => !goesAsText(command));
  const native = new Map(others.filter((c) => !c.source || c.source === "agent").map((c) => [c.name, c]));
  const promoted = new Set<SlashCommand>();
  const rows: SlashCommand[] = [];
  for (const skill of skills) {
    const twin = skill.name.startsWith("$") && native.get(shownName(skill));
    if (twin) {
      if (!promoted.has(twin)) rows.push(twin);
      promoted.add(twin);
      rows.push({ ...skill, explicitSkill: true });
    } else rows.push(skill);
  }
  return [...rows, ...others.filter((command) => !promoted.has(command))];
}

/// The menu's rows for `trigger`: every command at the prompt's start; mid-prompt, those that go as text (and extension commands, which write text).
export function slashMatches(commands: readonly SlashCommand[], trigger: SlashTrigger): SlashMatch[] {
  if (trigger.query.startsWith("$"))
    return matchCommands(
      commands.filter((c) => c.name.startsWith("$")),
      trigger.query,
      trigger.leading,
    );
  return trigger.leading
    ? matchCommands([...commands], trigger.query)
    : matchCommands(
        commands.filter((command) => goesAsText(command) || insertsText(command) || command.source === "saved"),
        trigger.query,
        false,
      );
}

/// Whether Return picks `match`, the highlighted row, for `query` (typed word without `/`). A listed row is always highlighted and Return takes it as Tab does (Leo, 2026-11-20: "i click enter and it should do it"); Esc closes the list leaving the word. Only the full name of a command taking no arguments is sent as typed: Return runs it. A `$word` (`mark` "$") is picked only once the arrows chose it (`arrowed`). Chat and New Tab both use this.
export function returnPicks(
  match: SlashMatch | undefined,
  query: string,
  arrowed = false,
  mark?: SlashTrigger["mark"],
): boolean {
  if (!match) return false;
  // A `$word` is often a price or shell variable (`$5`, `echo $BROWSER`): Return picks only after the arrows chose a row (Tab still picks); else it's text.
  if (mark === "$") return arrowed;
  if (match.command.explicitSkill && arrowed) return true;
  const name = shownName(match.command);
  const typed = query.replace(/^\$/, "");
  // An extension's command is only text: Return on its full name writes the text, never sends. A saved prompt typed in full is picked too.
  if ((insertsText(match.command) || match.command.source === "saved") && name === typed) return true;
  return !(name === typed && (!match.command.hint || match.command.source === "cmux"));
}

/// The names a `/name` word is a command by: `anywhere` mid-prompt, `leading` at the prompt's start. `descriptions`: each skill's and prompt's description by name, shown on hover.
export type SlashNames = {
  leading: ReadonlySet<string>;
  anywhere: ReadonlySet<string>;
  descriptions?: ReadonlyMap<string, string>;
};

export function slashNames(commands: readonly SlashCommand[] | undefined): SlashNames {
  // An extension's command never stays as `/name` (its pick writes text): no blue.
  const list = (commands ?? []).filter((command) => !insertsText(command));
  // A `$` skill by its shown name (`/emil-color`) and its own (`/$emil-color`).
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

/// `slashNames` kept while the list's names and kinds are unchanged: a chat snapshot rebuilds the list on every update, and the prompt recolours only when names change.
export function useSlashNames(commands: readonly SlashCommand[] | undefined): SlashNames {
  const key = (commands ?? [])
    .map(
      (command) =>
        `${goesAsText(command) ? "a" : "c"}${command.name}\u0000${goesAsText(command) ? command.description : ""}`,
    )
    .join("\n");
  const [kept] = useState(() => new SlashNamesCache(key, slashNames(commands)));
  const names = kept.key === key ? kept.names : slashNames(commands);
  useLayoutEffect(() => {
    kept.commit(key, names);
  }, [kept, key, names]);
  return names;
}

class SlashNamesCache {
  key: string;
  names: SlashNames;

  constructor(key: string, names: SlashNames) {
    this.key = key;
    this.names = names;
  }

  commit(key: string, names: SlashNames): void {
    this.key = key;
    this.names = names;
  }
}

/// Whether `text` uses a command the field draws blue (`slashTokens`): its first word by any command's name, a skill or saved prompt anywhere outside code.
export function usesCommand(text: string, names: SlashNames): boolean {
  if (!names.leading.size) return false;
  const lead = promptStart(text);
  return commandWords(text).some(
    ({ start, word }) => names.anywhere.has(word) || (start === lead && names.leading.has(word)),
  );
}

/// The command words in one text block: each `/name` starting the block or following a boundary, whose name `names` allows there. `lead`: where the prompt's first word starts in `text`, where every command counts. `from`/`to` limit the scan to words touching that span; a word cut by the text's start or end (`cutStart`/`cutEnd`) is skipped.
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

/// Commands matching `query`, best first: name prefix, then word start inside the name, then in-order subsequence; ties keep the agent's order. Names are as shown (`shownName`), ranges index that name, and a leading `$` is skipped. The full name typed ranks first (`/emil` lists `emil` above `emil-color`). `scattered` false drops subsequences: mid-prompt, `/dev` or `/s` is usually a path or word.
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

/// Where `needle` starts a word of `name` after `-`, `_`, `:`, `.` or `$` (some agents list `$name`), or -1.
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

/// What picking `name` writes over `trigger`'s `/word`: `back` characters before the caret and `forward` after it (rest of the word plus one space or tab) become `text`, `/name `. Surroundings stay; a line break or attachment after the word is kept. `cut`: `after` stops short of the block's end; a word rest running past it is left whole (never split a surrogate pair). With `insert` (an extension's command) the word becomes that text and the following space stays.
export function commandSplice(
  after: string,
  trigger: SlashTrigger,
  name: string,
  cut = false,
  insert?: string,
): { back: number; forward: number; text: string } {
  const word = /^[^\s\uFFFC]*/.exec(after)?.[0] ?? "";
  if (word.length === after.length && cut) return { back: trigger.length, forward: 0, text: insert ?? `/${name} ` };
  // A row with its own `insert` text (e.g. `@browser-use `) keeps trailing punctuation (`/brow|.` keeps the period).
  if (insert !== undefined)
    return { back: trigger.length, forward: word.replace(/[.,;:!?)\]"'\u201D\u2019]+$/, "").length, text: insert };
  const forward = word.length + (/^[ \t]/.test(after.slice(word.length)) ? 1 : 0);
  return { back: trigger.length, forward, text: `/${name} ` };
}

/// Prompt after picking `command` with no editor: `/name ` replacing a leading `/word`, or its insert text.
export function applyCommand(text: string, caret: number, command: SlashCommand): { text: string; caret: number } {
  if (insertsText(command)) {
    const rest = text.slice(caret).replace(/^\S*/, "");
    return { text: command.insert + rest, caret: command.insert.length };
  }
  const inserted = `/${pickedName(command)} `;
  const rest = text.slice(caret).replace(/^\S*\s?/, "");
  return { text: inserted + rest, caret: inserted.length };
}
