// The inline Markdown an agent writes in a question, its options' labels and their descriptions:
// `code`, **bold**, *italic* or _italic_, ~~struck~~, and a backslash escape. Claude Code's own card
// draws these as marks; drawn as plain text they showed their backticks and asterisks. Only marks:
// an option row is a button, so a link draws as its label (a link or chip inside the row would
// take the click that answers it), and nothing here loads, runs or opens anything.
import { Fragment, type ReactNode } from "react";

// Groups: code, bold, strikethrough, italic, link (its label), backslash escape. The same shapes
// the transcript's renderInline reads (conversation/Markdown.tsx), so an agent's text reads alike,
// and a little stricter where a question's short text needs it:
// - a mark's body may hold an escaped character and, in bold, a single `*` (`**a *b* c**`);
// - emphasis needs text on both sides of it (`*.ts or *.js` stays text) and never starts or ends
//   against a letter, digit, `/` or `\` (`snake_case_name`, `src/_gen_/x.ts`, a URL stay text);
// - a link's destination may hold one level of parentheses, its label no bracket.
// Every body is a run of disjoint alternatives, so a match is linear in the text it reads.
const MARKS = new RegExp(
  [
    /(`[^`\n]+`)/.source,
    /(\*\*(?=[^\s*])(?:\\.|[^*\\\n]|\*(?!\*))+(?<!\s)\*\*)/.source,
    /(~~(?=\S)(?:\\.|[^~\\\n])+(?<!\s)~~)/.source,
    "(" +
      /(?<![\p{L}\p{N}_*/\\])\*(?=[^\s*])(?:\\.|[^*\\\n])+(?<!\s)\*(?![\p{L}\p{N}_*/])/u.source +
      "|" +
      /(?<![\p{L}\p{N}_/\\])_(?=[^\s_])(?:\\.|[^_\\\n])+(?<!\s)_(?![\p{L}\p{N}_/])/u.source +
      ")",
    /(\[[^[\]\n]+\]\((?:[^()\s]|\([^()\s]*\))+\))/.source,
    /(\\[\\`*_{}[\]()#+\-.!$|~<>])/.source,
  ].join("|"),
  "gu",
);

/// Fast ASCII charCode pre-check for the six syntax starters (` * ~ _ [ \).
/// Plain labels skip the Unicode lookbehind RegExp completely.
function hasMarkTrigger(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code === 96 || code === 42 || code === 126 || code === 95 || code === 91 || code === 92) return true;
  }
  return false;
}

/// True when `text` holds a mark this reads (so plain text keeps its exact string).
// Built once: a non-global copy, so `test` keeps no `lastIndex` and a call builds no RegExp.
const HAS_MARK = new RegExp(MARKS.source, "u");
export const hasMarks = (text: string): boolean => hasMarkTrigger(text) && HAS_MARK.test(text);

/// `text` with its inline marks drawn; plain text comes back as the same string.
export function inlineText(text: string): ReactNode {
  if (!hasMarks(text)) return text;
  return marks(text, "m");
}

/// `text` as it reads with its marks drawn, as a string: for a caption or a name built from it.
export function plainText(text: string): string {
  if (!hasMarks(text)) return text;
  const savedLastIndex = MARKS.lastIndex;
  MARKS.lastIndex = 0;
  let out = "";
  let last = 0;
  let match: RegExpExecArray | null;
  while ((match = MARKS.exec(text)) !== null) {
    const at = match.index;
    if (at > last) out += text.slice(last, at);
    const whole = match[0];
    const resume = MARKS.lastIndex;
    if (match[1]) out += whole.slice(1, -1);
    else if (match[2] || match[3]) out += plainText(whole.slice(2, -2));
    else if (match[4]) out += plainText(whole.slice(1, -1));
    else if (match[5]) out += plainText(whole.slice(1, whole.indexOf("](")));
    else out += whole.slice(1);
    MARKS.lastIndex = resume;
    last = at + whole.length;
  }
  MARKS.lastIndex = savedLastIndex;
  return last < text.length ? out + text.slice(last) : out;
}

function marks(text: string, key: string): ReactNode[] {
  if (!hasMarkTrigger(text)) return [text];
  const savedLastIndex = MARKS.lastIndex;
  MARKS.lastIndex = 0;
  const out: ReactNode[] = [];
  let last = 0;
  let index = 0;
  let match: RegExpExecArray | null;
  while ((match = MARKS.exec(text)) !== null) {
    const at = match.index;
    if (at > last) out.push(text.slice(last, at));
    const whole = match[0];
    const k = `${key}.${index++}`;
    const resume = MARKS.lastIndex;
    if (match[1])
      out.push(
        <code key={k} className="acpmux-question-code">
          {whole.slice(1, -1)}
        </code>,
      );
    else if (match[2]) out.push(<strong key={k}>{marks(whole.slice(2, -2), k)}</strong>);
    else if (match[3]) out.push(<del key={k}>{marks(whole.slice(2, -2), k)}</del>);
    else if (match[4]) out.push(<em key={k}>{marks(whole.slice(1, -1), k)}</em>);
    else if (match[5]) out.push(<Fragment key={k}>{marks(whole.slice(1, whole.indexOf("](")), k)}</Fragment>);
    else out.push(whole.slice(1));
    MARKS.lastIndex = resume;
    last = at + whole.length;
  }
  MARKS.lastIndex = savedLastIndex;
  if (last < text.length) out.push(text.slice(last));
  return out;
}
