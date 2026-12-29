import { useEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { readFileSearch, type FileMatch, type FileSearchSource } from "./fileSearchModel";

/// How long typing settles before the picker asks again (as Search files does).
// motion-allow: a typing debounce
const MENTION_DEBOUNCE_MS = 80;

const MENTION_QUERY_RE = /(^|\s|&#x20;|&#32;|&nbsp;)@((?:\\.|(?!&#x20;|&#32;|&nbsp;)[^\s\\@])*)$/i;
const UNESCAPE_RE = /\\(.)/g;
const WHITESPACE_RE = /\s/;
const MENTION_ESCAPE_RE = /[\\`*_[\]~<&]/g;

function hasOddBackticksBefore(text: string, limit: number): boolean {
  if (limit <= 0) return false;
  let pos = text.indexOf("`");
  if (pos < 0 || pos >= limit) return false;
  let odd = true;
  while ((pos = text.indexOf("`", pos + 1)) >= 0 && pos < limit) {
    odd = !odd;
  }
  return odd;
}

/// The `@` picker (cx-ncc.68): typing `@` at a word start in the prompt lists other chats, then the
/// folders and files of the chat's folder that match what follows, under the caret, the way the
/// Claude and Codex apps do. Picking one writes it in place of what was typed (mentionItems.ts).

/// The `@word` before the caret: where its `@` starts in the markdown and the word typed so far
/// (backslash escapes undone), or undefined when the caret is not in one. An `@` inside a word (an
/// email address) or inside an inline code span is not a mention. The prompt's markdown writes a
/// space after an escaped character as an entity (`\_\_init\_\_.py&#x20;`), which ends the word too.
export function mentionQuery(markdown: string, at: number): { start: number; query: string } | undefined {
  if (at === 0 || Number.isNaN(at)) return undefined;
  // A mention never spans a line, so only the caret's line is read: per key, not per draft.
  const line = markdown.lastIndexOf("\n", at - 1) + 1;
  let before: string;
  if (at > 0) {
    const end = at < markdown.length ? at : markdown.length;
    if (line >= end) return undefined;
    // Only scan the caret's line (never the whole draft): skip slice and regex when the line has no `@`.
    const atPos = markdown.indexOf("@", line);
    if (atPos < 0 || atPos >= end) return undefined;
    before = markdown.slice(line, end);
  } else {
    before = markdown.slice(line, at);
    if (!before.includes("@")) return undefined;
  }
  const found = MENTION_QUERY_RE.exec(before);
  if (!found) return undefined;
  const rawQuery = found[2]!;
  const start = line + before.length - rawQuery.length - 1;
  // An odd number of backticks before it: inside a code span.
  if (hasOddBackticksBefore(markdown, start)) return undefined;
  return { start, query: rawQuery.includes("\\") ? rawQuery.replace(UNESCAPE_RE, "$1") : rawQuery };
}

/// Where the caret, counted in the characters the prompt shows, falls in its markdown: a
/// backslash escape and a character reference (the serializer's `&#x20;`) each show as one, and so
/// does an attachment placed in the text: the editor counts its atom as one place, the markdown
/// holds its whole token (attachments.ts inlineToken).
/// The prompt's every render asks this for the caret, so it runs over the plain stretches between
/// escapes natively: a caret at the end of a 200,000-character draft took one regex per character.
const ESCAPE_START = /[\\&\uFFFC]/g;
const ESCAPE = /\\[!-/:-@[-`{-~]|&(#x[0-9a-f]+|#[0-9]+|[a-z][a-z0-9]*);|\uFFFC[\w.~%-]+\uFFFC/iy;
// perf-hot: 1ms composer-draft-typing
export function markdownOffset(markdown: string, shown: number): number {
  // A caret at or past the markdown end is already mapped. This is the ordinary append case for
  // plain prompt text, and avoids scanning the whole draft for escape starters on every key.
  if (shown >= markdown.length) return markdown.length;
  let index = 0;
  let count = 0;
  while (count < shown && index < markdown.length) {
    // Only `\`, `&` and U+FFFC can start an escape: every character before the next one shows as one.
    ESCAPE_START.lastIndex = index;
    const next = ESCAPE_START.exec(markdown)?.index ?? markdown.length;
    if (next - index >= shown - count) return index + (shown - count);
    count += next - index;
    index = next;
    if (index >= markdown.length) break;
    ESCAPE.lastIndex = index;
    index += ESCAPE.exec(markdown)?.[0].length ?? 1;
    count += 1;
  }
  return index;
}

/// `@path ` as the prompt's markdown writes it: quoted when the path has a space (an agent reads a
/// mention up to the first one), with markdown's specials escaped so `__init__.py` is not bold.
/// `shown` is what the person sees, for the caret.
export function mentionText(path: string): { markdown: string; shown: string } {
  const shown = `@${WHITESPACE_RE.test(path) ? `"${path}"` : path} `;
  return { markdown: shown.replace(MENTION_ESCAPE_RE, "\\$&"), shown };
}

export type MentionState =
  | { kind: "idle" }
  | { kind: "searching"; results: FileMatch[] }
  | { kind: "done"; results: FileMatch[] }
  | { kind: "failed" };

/// The files matching `query` (undefined: the picker is closed), asked of `search` once typing
/// settles; only the newest answer lands.
export function useMentionSearch(search: FileSearchSource | undefined, query: string | undefined): MentionState {
  const [state, setState] = useState<MentionState>({ kind: "idle" });
  const generation = useRef(0);
  useEffect(() => {
    const ask = ++generation.current;
    const text = query?.trim();
    if (!search || !text) {
      setState({ kind: "idle" });
      return;
    }
    setState((current) => ({
      kind: "searching",
      results: current.kind === "done" || current.kind === "searching" ? current.results : [],
    }));
    const start = Date.now();
    const dueAt = start + MENTION_DEBOUNCE_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    let active = true;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const stop = () => {
      active = false;
      clear();
      unsubscribe?.();
      unsubscribe = undefined;
    };
    const run = () => {
      timer = undefined;
      if (!active) return;
      stop();
      search(text).then(
        (reply) => {
          if (ask !== generation.current) return;
          const result = readFileSearch(reply);
          setState(result ? { kind: "done", results: result.results } : { kind: "failed" });
        },
        () => {
          if (ask === generation.current) setState({ kind: "failed" });
        },
      );
    };
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        run();
        return;
      }
      // timeout: mention file-search typing debounce; hibernates while hidden.
      timer = setTimeout(run, left);
    };
    if (!isPageHidden()) arm(start);
    if (active) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (!active) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return stop;
  }, [search, query]);
  return state;
}

const NONE: FileMatch[] = [];
export const mentionResults = (state: MentionState): FileMatch[] =>
  state.kind === "done" || state.kind === "searching" ? state.results : NONE;
