import { type ReactNode } from "react";

/// A run with no space at least this long gets break points; shorter ones fit on any line.
const LONG_TOKEN = 24;
const HAS_LONG_TOKEN = /\S{24}/;
/// Where a long token may end a line: after a range's `..`, a path's `/`, or one of `-_.:=&?#@,`.
const BREAK_AFTER = /\.\.\.?|[/\\\-_.:=&?#@,]/g;
const SPACE = /(\s+)/;

/// `text` with `<wbr>` after each break point of its long tokens; the same string when it has none.
export function softBreaks(text: string, key: string): ReactNode[] {
  if (text.length < LONG_TOKEN || !HAS_LONG_TOKEN.test(text)) return [text];
  const out: ReactNode[] = [];
  let plain = "";
  let index = 0;
  for (const word of text.split(SPACE)) {
    if (word.length < LONG_TOKEN || SPACE.test(word)) {
      plain += word;
      continue;
    }
    let at = 0;
    BREAK_AFTER.lastIndex = 0;
    for (let m = BREAK_AFTER.exec(word); m !== null; m = BREAK_AFTER.exec(word)) {
      const end = m.index + m[0].length;
      if (end >= word.length) break;
      plain += word.slice(at, end);
      out.push(plain, <wbr key={`${key}-wbr${index++}`} />);
      plain = "";
      at = end;
    }
    plain += word.slice(at);
  }
  if (!out.length) return [text];
  if (plain) out.push(plain);
  return out;
}

/// Where a long code token may end a line: as `BREAK_AFTER`, but never at a hyphen.
const CODE_BREAK_AFTER = /\.\.\.?|[/\\_.:=&?#@,]/g;
/// A hyphenated piece of code longer than this may still break at its hyphens, so it never runs out of
/// the column; a name, a branch or a host (`cloud-chats-7`, `feat-cmux-next`) is far shorter.
const NOBR_MAX = 40;

/// A code span's text, as `softBreaks` gives a long token break points, except that no line ends at a
/// hyphen: each hyphenated piece is one `.cv-nobr` run (cmux#65928: `cloud-` above, `chats-7` below,
/// the browser's own break after a hyphen). Invisible: Copy and Find read the same text.
export function codeBreaks(text: string, key: string): ReactNode[] {
  if (!text.includes("-")) return softBreaks(text, key);
  const out: ReactNode[] = [];
  let index = 0;
  const piece = (part: string) => {
    if (!part) return;
    if (part.includes("-") && part.length <= NOBR_MAX)
      out.push(
        <span key={`${key}-nobr${index++}`} className="cv-nobr">
          {part}
        </span>,
      );
    else out.push(part);
  };
  const parts = text.split(SPACE);
  for (let i = 0; i < parts.length; i += 1) {
    const word = parts[i]!;
    if (!word) continue;
    if (!word.includes("-") || SPACE.test(word)) {
      if (word.length < LONG_TOKEN || !HAS_LONG_TOKEN.test(word)) {
        out.push(word);
      } else {
        const broken = softBreaks(word, `${key}-w${index++}`);
        for (let b = 0; b < broken.length; b += 1) {
          if (broken[b] !== "") out.push(broken[b]);
        }
      }
      continue;
    }
    let at = 0;
    if (word.length >= LONG_TOKEN) {
      CODE_BREAK_AFTER.lastIndex = 0;
      for (let m = CODE_BREAK_AFTER.exec(word); m !== null; m = CODE_BREAK_AFTER.exec(word)) {
        const end = m.index + m[0].length;
        if (end >= word.length) break;
        piece(word.slice(at, end));
        out.push(<wbr key={`${key}-wbr${index++}`} />);
        at = end;
      }
    }
    piece(word.slice(at));
  }
  return out;
}

/// `nodes` with each string's long tokens given break points (softBreaks).
export function softBreakNodes(nodes: ReactNode[], key: string): ReactNode[] {
  let needsBreaks = false;
  for (let i = 0; i < nodes.length; i += 1) {
    const node = nodes[i];
    if (typeof node === "string" && node.length >= LONG_TOKEN && HAS_LONG_TOKEN.test(node)) {
      needsBreaks = true;
      break;
    }
  }
  if (!needsBreaks) return nodes;
  const out: ReactNode[] = [];
  for (let i = 0; i < nodes.length; i += 1) {
    const node = nodes[i];
    if (typeof node === "string") {
      if (node.length < LONG_TOKEN || !HAS_LONG_TOKEN.test(node)) {
        out.push(node);
      } else {
        const broken = softBreaks(node, `${key}-${i}`);
        for (let b = 0; b < broken.length; b += 1) out.push(broken[b]);
      }
    } else {
      out.push(node);
    }
  }
  return out;
}
