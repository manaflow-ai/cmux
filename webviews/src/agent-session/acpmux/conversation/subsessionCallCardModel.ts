/// The card's line for a session not waiting: what it does now, or, failed, why. Only a `doing` line
/// that repeats the prompt shown under the card is left out; an error always stays, even one that
/// starts like the prompt (Codex review of #27240), and stands in for a `doing` line left out.
export function sessionLine(
  doing: string | undefined,
  error: string | undefined,
  failed: boolean,
  shown?: string,
): string | undefined {
  const step = doing && !(shown && repeatsPrompt(doing, shown)) ? doing : undefined;
  return step ?? (failed ? error : undefined);
}

/// Whether a session's `doing` line only repeats the start of the prompt shown under it: acpmux
/// names a new session from its prompt, so its first line is that prompt's opening words, often cut
/// with an ellipsis. Compared on words, ignoring whitespace, case and a trailing ellipsis.
const WORKING_ON_PREFIX_RE = /^\s*Working on:\s*/iu;
const WS_CHAR_RE = /\s/u;
const WORD_RE = /\S+/gu;

function trimTrailingEllipsis(text: string): { end: number; cut: boolean } {
  let end = text.length;
  while (end > 0 && WS_CHAR_RE.test(text[end - 1]!)) end -= 1;
  if (end > 0 && text.charCodeAt(end - 1) === 0x2026) return { end: end - 1, cut: true };
  if (end >= 3 && text.charCodeAt(end - 1) === 46 && text.charCodeAt(end - 2) === 46 && text.charCodeAt(end - 3) === 46)
    return { end: end - 3, cut: true };
  return { end: text.length, cut: false };
}

function nextWord(text: string, from: number, limit: number): { word: string; next: number } | null {
  if (from >= limit) return null;
  WORD_RE.lastIndex = from;
  const match = WORD_RE.exec(text);
  if (!match || match.index >= limit) return null;
  const matchEnd = match.index + match[0].length;
  const stop = matchEnd > limit ? limit : matchEnd;
  const raw = stop === matchEnd ? match[0] : text.slice(match.index, stop);
  return { word: raw.toLowerCase(), next: stop };
}

export function repeatsPrompt(line: string, prompt: string): boolean {
  // The line as it came first: a prompt may itself start with "Working on:". Then without acpmux's
  // own prefix for a session with no step yet, "Working on: <prompt, cut>" (hub/subsession_send.rs).
  const bare = line.replace(WORKING_ON_PREFIX_RE, "");
  return startsPrompt(line, prompt) || (bare !== line && startsPrompt(bare, prompt));
}

/// Whether `line` is the start of `prompt`, word for word, ignoring case and whitespace. Only a line
/// that says it is cut (it ends in an ellipsis) may stop mid-word, so a real step ("Fix bug") never
/// hides behind its prompt ("Fix bugs ...").
function startsPrompt(line: string, prompt: string): boolean {
  const lineTrim = trimTrailingEllipsis(line);
  let curLine = nextWord(line, 0, lineTrim.end);
  if (!curLine) return false;
  const promptTrim = trimTrailingEllipsis(prompt);
  let promptPos = 0;
  while (curLine) {
    const curPrompt = nextWord(prompt, promptPos, promptTrim.end);
    if (!curPrompt) return false;
    promptPos = curPrompt.next;
    const followingLine = nextWord(line, curLine.next, lineTrim.end);
    const ok =
      lineTrim.cut && !followingLine ? curPrompt.word.startsWith(curLine.word) : curPrompt.word === curLine.word;
    if (!ok) return false;
    curLine = followingLine;
  }
  return true;
}
