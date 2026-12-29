// Inspector picks in a sent prompt's text (SentUIPick.tsx). The composer sends a pick as a text
// attachment, its name over its report in a fence (attachments.ts `promptText`): "UI: span", then
// ```` ``` ````, "cmux NEXT app-owned webview selection" and the report's lines, then the fence. The
// bubble draws each such block as the composer's chip, which opens the report in place; the text
// around it reads as before. The recorded text is unchanged: Copy and Edit keep it whole.
import { BROWSER_PICK_HEADER } from "../composer/browserPickModel";
import { UI_PICK_HEADER } from "../composer/uiPickModel";

export type SentPromptSegment = { kind: "text"; text: string } | { kind: "pick"; name: string; text: string };

/// The first lines of the picks a bubble draws as chips: an inspector pick's report and a browser
/// pick's card (composer/browserPickModel.ts), which goes the same way.
const UI_HEADER_LEN = UI_PICK_HEADER.length;
const BROWSER_HEADER_LEN = BROWSER_PICK_HEADER.length;

function isJsWhitespace(code: number): boolean {
  if (code <= 0x20) return code === 0x20 || (code >= 0x09 && code <= 0x0d);
  if (code < 0xa0) return false;
  return (
    code === 0xa0 ||
    code === 0x1680 ||
    (code >= 0x2000 && code <= 0x200a) ||
    code === 0x2028 ||
    code === 0x2029 ||
    code === 0x202f ||
    code === 0x205f ||
    code === 0x3000 ||
    code === 0xfeff
  );
}

function hasNonWhitespace(text: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    if (!isJsWhitespace(text.charCodeAt(i))) return true;
  }
  return false;
}

/// The prompt's text split around its picks, or undefined when it holds none (the common case: one
/// substring test). The text between two blocks keeps its words; the line breaks that only set a
/// block apart go, the chip being a block of its own.
export function sentUIPickSegments(text: string): SentPromptSegment[] | undefined {
  let nextUi = text.indexOf(UI_PICK_HEADER);
  let nextBrowser = text.indexOf(BROWSER_PICK_HEADER);
  if (nextUi < 0 && nextBrowser < 0) return undefined;

  const len = text.length;
  let segments: SentPromptSegment[] | undefined;
  let at = 0;

  while (nextUi >= 0 || nextBrowser >= 0) {
    let headerPos: number;
    let headerLen: number;
    if (nextUi >= 0 && (nextBrowser < 0 || nextUi <= nextBrowser)) {
      headerPos = nextUi;
      headerLen = UI_HEADER_LEN;
    } else {
      headerPos = nextBrowser;
      headerLen = BROWSER_HEADER_LEN;
    }

    const advanceOne = () => {
      const nextFrom = headerPos + 1;
      if (nextUi === headerPos) nextUi = text.indexOf(UI_PICK_HEADER, nextFrom);
      if (nextBrowser === headerPos) nextBrowser = text.indexOf(BROWSER_PICK_HEADER, nextFrom);
    };

    /// A pick's block: its name's line, a fence of three or more backticks (with any info string), the
    /// report from its header line, and the same fence on a line of its own.
    const afterHeader = headerPos + headerLen;
    if (
      headerPos === 0 ||
      text.charCodeAt(headerPos - 1) !== 10 ||
      afterHeader >= len ||
      text.charCodeAt(afterHeader) !== 10
    ) {
      advanceOne();
      continue;
    }

    const fenceLineEnd = headerPos - 1;
    const fenceLineStart = text.lastIndexOf("\n", fenceLineEnd - 1) + 1;
    if (fenceLineStart === 0) {
      advanceOne();
      continue;
    }

    let ticks = 0;
    while (fenceLineStart + ticks < fenceLineEnd && text.charCodeAt(fenceLineStart + ticks) === 96) {
      ticks += 1;
    }
    if (ticks < 3) {
      advanceOne();
      continue;
    }

    let infoHasBacktick = false;
    for (let i = fenceLineStart + ticks; i < fenceLineEnd; i += 1) {
      if (text.charCodeAt(i) === 96) {
        infoHasBacktick = true;
        break;
      }
    }
    if (infoHasBacktick) {
      advanceOne();
      continue;
    }

    const nameLineEnd = fenceLineStart - 1;
    const nameLineStart = nameLineEnd > 0 ? text.lastIndexOf("\n", nameLineEnd - 1) + 1 : 0;
    const minStart = at === 0 ? 0 : at + 1;
    if (nameLineStart >= nameLineEnd || nameLineStart < minStart) {
      advanceOne();
      continue;
    }

    // Find the earliest closing fence matching exact backtick count on a line of its own.
    let bodyEnd = -1;
    let blockEnd = -1;
    let scan = afterHeader;
    while (scan < len) {
      const lineStart = scan + 1;
      const nextNl = text.indexOf("\n", lineStart);
      const lineEnd = nextNl < 0 ? len : nextNl;
      if (lineEnd - lineStart === ticks) {
        let allTicks = true;
        for (let i = lineStart; i < lineEnd; i += 1) {
          if (text.charCodeAt(i) !== 96) {
            allTicks = false;
            break;
          }
        }
        if (allTicks) {
          bodyEnd = scan;
          blockEnd = lineEnd;
          break;
        }
      }
      if (nextNl < 0) break;
      scan = nextNl;
    }

    if (bodyEnd < 0) {
      advanceOne();
      continue;
    }

    if (segments === undefined) segments = [];
    let beforeEnd = nameLineStart;
    while (beforeEnd > at && isJsWhitespace(text.charCodeAt(beforeEnd - 1))) beforeEnd -= 1;
    if (beforeEnd > at && hasNonWhitespace(text, at, beforeEnd)) {
      segments.push({ kind: "text", text: text.slice(at, beforeEnd) });
    }
    segments.push({
      kind: "pick",
      name: text.slice(nameLineStart, nameLineEnd).trim(),
      text: text.slice(headerPos, bodyEnd),
    });
    at = blockEnd;
    if (nextUi >= 0 && nextUi < blockEnd) nextUi = text.indexOf(UI_PICK_HEADER, blockEnd);
    if (nextBrowser >= 0 && nextBrowser < blockEnd) nextBrowser = text.indexOf(BROWSER_PICK_HEADER, blockEnd);
  }

  if (segments === undefined) return undefined;
  let afterStart = at;
  while (afterStart < len && isJsWhitespace(text.charCodeAt(afterStart))) afterStart += 1;
  if (afterStart < len) segments.push({ kind: "text", text: text.slice(afterStart) });
  return segments;
}

/// A text file's stored body when it is one inspector pick's block, as the composer sends a pick
/// placed in the prompt (inlinePrompt.ts): its chip draws it (InlinePromptContent.tsx).
export function sentUIPick(stored: string): Extract<SentPromptSegment, { kind: "pick" }> | undefined {
  const segments = sentUIPickSegments(stored);
  const only = segments?.length === 1 ? segments[0] : undefined;
  return only?.kind === "pick" ? only : undefined;
}

/// A sent prompt's text as Find reads it where its picks draw as chips (SentUIPick.tsx): the text
/// around each pick and the report its chip opens to, never the name and fence it went with, so a
/// match never points at undrawn words. The text unchanged when it holds no pick.
export function sentPromptFindText(text: string): string {
  const segments = sentUIPickSegments(text);
  if (!segments) return text;
  if (segments.length === 1) return segments[0]!.text;
  let out = segments[0]!.text;
  for (let i = 1; i < segments.length; i += 1) {
    out += `\n${segments[i]!.text}`;
  }
  return out;
}
