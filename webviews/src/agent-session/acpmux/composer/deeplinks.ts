import { appHref, safeHref } from "../replyHref";

// The cmux deeplinks in a text: a cmux app link (`cmux://workspace/ws_…`, `cmux-nightly://agent/…`,
// in any build's scheme) or a web deeplink (`https://cmux.com/deeplink/…`). The draft finds them
// (deeplinkTokens.ts) to draw a known one as its chip, and a sent prompt opens them
// (conversation/PromptText.tsx). No editor code here, so the transcript can read it without
// loading the editor.

export type Deeplink = { start: number; end: number; href: string };

// A link starts at a word boundary (not inside a path or another URL) and runs to the first space,
// bracket or U+FFFC (the draft's reading of an attachment or other leaf placed in the text, which
// is never part of a URL: an image pasted right after a link had turned the link back into plain
// text, Leo 2026-11-09); trailing sentence punctuation stays text, as chips/paths.ts reads a URL.
const DEEPLINK =
  /(?<![\w/.:~@+-])(?:cmux(?:-[a-z0-9-]+)?:\/\/|https:\/\/(?:www\.)?cmux\.com(?:\/[a-z]{2}(?:-[A-Z]{2})?)?\/deeplink\/)[^\s<>()"'`[\]\uFFFC]*/g;

/// Where the run of link characters that holds `index` starts: the character after the last space or
/// bracket or leaf before it (the characters DEEPLINK ends a link at).
const RUN_END = /[\s<>()"'`[\]\uFFFC]/;
const TRAILING_WS = /\s$/;
const LEADING_WS = /^\s/;

function isRunEnd(text: string, idx: number): boolean {
  const code = text.charCodeAt(idx);
  if (code <= 32) return code === 32 || (code >= 9 && code <= 13);
  if (code < 128) {
    return (
      code === 60 ||
      code === 62 ||
      code === 40 ||
      code === 41 ||
      code === 34 ||
      code === 39 ||
      code === 96 ||
      code === 91 ||
      code === 93
    );
  }
  if (code === 0xfffc || code === 0x00a0 || code === 0xfeff) return true;
  return RUN_END.test(text[idx]!);
}

function runStart(text: string, index: number): number {
  let at = index;
  while (at > 0 && !isRunEnd(text, at - 1)) at -= 1;
  return at;
}

function trimTrailingPunct(raw: string): string {
  let end = raw.length;
  while (end > 0) {
    const c = raw.charCodeAt(end - 1);
    if (
      c === 46 || // .
      c === 44 || // ,
      c === 59 || // ;
      c === 58 || // :
      c === 33 || // !
      c === 63 || // ?
      c === 42 || // *
      c === 95 // _
    ) {
      end -= 1;
    } else {
      break;
    }
  }
  return end === raw.length ? raw : raw.slice(0, end);
}

/// The cmux deeplinks in `text`, each one a link the pane opens (`appHref` or `safeHref`). One inside
/// another URL (`https://example.com/?next=cmux://session/s1`) is that URL's, never a link of its own
/// (review of #38166, F2): the page draws the whole URL, as it did before the chips.
export function deeplinks(text: string): Deeplink[] {
  if (!text.includes("cmux") || !text.includes("://")) return [];
  const out: Deeplink[] = [];
  DEEPLINK.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = DEEPLINK.exec(text)) !== null) {
    const matchIndex = match.index;
    const from = runStart(text, matchIndex);
    if (from < matchIndex) {
      const priorScheme = text.indexOf("://", from);
      if (priorScheme !== -1 && priorScheme < matchIndex) continue;
    }
    const value = trimTrailingPunct(match[0]);
    const href = value.startsWith("https:") ? safeHref(value) && value : appHref(value);
    if (href) out.push({ start: matchIndex, end: matchIndex + value.length, href });
  }
  return out;
}

/// A paste of `text` with a space after it when it ends in a cmux deeplink and `next` (the draft's
/// character after the caret, "" at the line's end) is not already a space: the link's chip ends at
/// the first space, so a key typed right after the paste joined the link and redrew it (Leo,
/// 2026-11-12: "pasting these types of links that get visually formatted should be automatically
/// adding a space after when pasting"). Trailing punctuation already ends a link, so it gets none.
/// `pastedFrom` is where the paste starts in `text`: a link begun before it is one the person is
/// editing (a paste into its middle), never split with a space.
export function spacedAfterDeeplink(text: string, next: string, pastedFrom = 0): string {
  if (!text.includes("cmux") || !text.includes("://") || TRAILING_WS.test(text) || LEADING_WS.test(next)) return text;
  const links = deeplinks(text);
  const last = links.length > 0 ? links[links.length - 1] : undefined;
  return last && last.end === text.length && last.start >= pastedFrom ? `${text} ` : text;
}
