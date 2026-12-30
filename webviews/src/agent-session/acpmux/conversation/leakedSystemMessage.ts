// Strips Antigravity's internal `<SYSTEM_MESSAGE>` turn framing when a long-context model
// fails to emit EOS and hallucinates a simulated `user\nThe following is a <SYSTEM_MESSAGE>...`
// continuation inside its own `agent_message_chunk` output.
//
// Legitimate prose quoting `<SYSTEM_MESSAGE>` inline (e.g. inside backticks or sentences) or
// inside Markdown fenced code blocks is preserved verbatim.

const PREAMBLE =
  "The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.";
const PREAMBLE_ANCHOR = "The following is a <SYSTEM_MESSAGE>";
const PREAMBLE_SENTENCE = "The following is a <SYSTEM_MESSAGE> not actually sent by the user.";
const HOLD_PREAMBLE_MIN_PREFIX = "The following is a ";
const OPEN_TAG = "<SYSTEM_MESSAGE>";
const MESSAGE_HEADER_PREFIX = "[Message] ";

type LineInfo = {
  text: string;
  contentEnd: number;
  inFence: boolean;
};

function fenceMarker(line: string): { char: "`" | "~"; len: number; rest: string } | undefined {
  let i = 0;
  while (i < line.length && i < 3 && line.charCodeAt(i) === 32) i += 1;
  const ch = line[i];
  if (ch !== "`" && ch !== "~") return undefined;
  let j = i;
  while (j < line.length && line[j] === ch) j += 1;
  const len = j - i;
  if (len < 3) return undefined;
  return { char: ch, len, rest: line.slice(j) };
}

function scanLines(text: string): LineInfo[] {
  const lines: LineInfo[] = [];
  let fenceChar: "`" | "~" | undefined;
  let fenceLen = 0;
  let start = 0;
  const len = text.length;
  while (start <= len) {
    const nl = text.indexOf("\n", start);
    const rawEnd = nl < 0 ? len : nl;
    const contentEnd = rawEnd > start && text.charCodeAt(rawEnd - 1) === 13 ? rawEnd - 1 : rawEnd;
    const line = text.slice(start, contentEnd);
    const wasInFence = fenceChar !== undefined;
    let isFenceLine = false;
    const marker = fenceMarker(line);
    if (!wasInFence) {
      if (marker && (marker.char === "~" || !marker.rest.includes("`"))) {
        fenceChar = marker.char;
        fenceLen = marker.len;
        isFenceLine = true;
      }
    } else if (marker && marker.char === fenceChar && marker.len >= fenceLen && marker.rest.trim() === "") {
      fenceChar = undefined;
      fenceLen = 0;
      isFenceLine = true;
    }
    lines.push({ text: line, contentEnd, inFence: wasInFence || isFenceLine });
    if (nl < 0) break;
    start = nl + 1;
  }
  return lines;
}

function isAntigravityMessageHeader(line: string): boolean {
  return (
    line.startsWith(MESSAGE_HEADER_PREFIX) &&
    (line.includes("sender=") || line.includes("timestamp=") || line.includes("content="))
  );
}

function cutBeforeLeak(text: string, lines: readonly LineInfo[], leakLine: number): string {
  let cutLine = leakLine;
  if (cutLine > 0 && !lines[cutLine - 1]!.inFence && lines[cutLine - 1]!.text === "user") cutLine -= 1;
  while (cutLine > 0 && lines[cutLine - 1]!.text.trim() === "") cutLine -= 1;
  if (cutLine === 0) return "";
  return text.slice(0, lines[cutLine - 1]!.contentEnd);
}

/// Removes a leaked Antigravity `user\nThe following is a <SYSTEM_MESSAGE>...` continuation from
/// an assistant reply. Fast-paths to the input string unchanged when `<SYSTEM_MESSAGE>` is absent.
export function stripLeakedSystemMessage(text: string): string {
  if (!text || !text.includes(OPEN_TAG)) return text;
  const lines = scanLines(text);
  for (let i = 0; i < lines.length; i += 1) {
    const entry = lines[i]!;
    if (entry.inFence) continue;
    const line = entry.text;
    const isFullPreamble = line.startsWith(PREAMBLE_SENTENCE);
    const isStreamingPreamble = i === lines.length - 1 && line.startsWith(PREAMBLE_ANCHOR) && PREAMBLE.startsWith(line);
    const isBareEnvelope =
      line === OPEN_TAG &&
      i + 1 < lines.length &&
      !lines[i + 1]!.inFence &&
      isAntigravityMessageHeader(lines[i + 1]!.text);
    if (isFullPreamble || isStreamingPreamble || isBareEnvelope) return cutBeforeLeak(text, lines, i);
  }
  return text;
}

/// While an assistant reply is actively streaming, holds back an unconfirmed trailing `user\n`
/// role header, direct preamble prefix (`The following is a ...`), or bare `<SYSTEM_MESSAGE>` /
/// `[Message]` header prefix so it does not flash for a frame before the next chunk confirms the
/// leaked turn. Once streaming ends, callers pass the full text without holding back.
/// Extracts the trimmed-CR text of the last non-empty line and the line immediately preceding it
/// in O(tail length) without scanning the entire reply.
function tailCandidateLines(text: string): { last: string; prev: string } | undefined {
  let end = text.length;
  while (end > 0) {
    const nl = text.lastIndexOf("\n", end - 1);
    const start = nl + 1;
    const contentEnd = end > start && text.charCodeAt(end - 1) === 13 ? end - 1 : end;
    if (contentEnd > start) {
      const last = text.slice(start, contentEnd);
      if (nl < 0) return { last, prev: "" };
      const prevNl = text.lastIndexOf("\n", nl - 1);
      const prevStart = prevNl + 1;
      const prevContentEnd = nl > prevStart && text.charCodeAt(nl - 1) === 13 ? nl - 1 : nl;
      return { last, prev: text.slice(prevStart, prevContentEnd) };
    }
    if (nl < 0) return undefined;
    end = nl;
  }
  return undefined;
}

export function holdLeakedSystemMessageTail(text: string): string {
  if (!text) return text;
  const candidate = tailCandidateLines(text);
  if (!candidate) return text;
  const { last: lastLine, prev: prevLine } = candidate;
  const matchesTail =
    lastLine === "user" ||
    lastLine === OPEN_TAG ||
    (lastLine.startsWith(HOLD_PREAMBLE_MIN_PREFIX) && PREAMBLE.startsWith(lastLine)) ||
    (prevLine === "user" && (PREAMBLE.startsWith(lastLine) || OPEN_TAG.startsWith(lastLine))) ||
    (prevLine === OPEN_TAG &&
      (MESSAGE_HEADER_PREFIX.startsWith(lastLine) || lastLine.startsWith(MESSAGE_HEADER_PREFIX)));
  if (!matchesTail) return text;
  const lines = scanLines(text);
  let lastNonEmpty = lines.length - 1;
  while (lastNonEmpty >= 0 && lines[lastNonEmpty]!.text === "") lastNonEmpty -= 1;
  if (lastNonEmpty < 0) return text;
  const last = lines[lastNonEmpty]!;
  if (last.inFence) return text;

  // 1. Standalone trailing `user` line (after `\n`, `\n\n`, or at start of message).
  if (last.text === "user") {
    return cutBeforeLeak(text, lines, lastNonEmpty);
  }

  // 2. Standalone `user` line followed immediately by a prefix of the preamble or `<SYSTEM_MESSAGE>`.
  if (
    lastNonEmpty > 0 &&
    !lines[lastNonEmpty - 1]!.inFence &&
    lines[lastNonEmpty - 1]!.text === "user" &&
    (PREAMBLE.startsWith(last.text) || OPEN_TAG.startsWith(last.text))
  ) {
    return cutBeforeLeak(text, lines, lastNonEmpty);
  }

  // 3. Bare preamble prefix without a `user` line (`The following is a ...`).
  if (last.text.startsWith(HOLD_PREAMBLE_MIN_PREFIX) && PREAMBLE.startsWith(last.text)) {
    return cutBeforeLeak(text, lines, lastNonEmpty);
  }

  // 4. Bare `<SYSTEM_MESSAGE>` tag at tail, or `<SYSTEM_MESSAGE>` followed by a `[Message]` header prefix.
  if (last.text === OPEN_TAG) {
    return cutBeforeLeak(text, lines, lastNonEmpty);
  }
  if (
    lastNonEmpty > 0 &&
    !lines[lastNonEmpty - 1]!.inFence &&
    lines[lastNonEmpty - 1]!.text === OPEN_TAG &&
    (MESSAGE_HEADER_PREFIX.startsWith(last.text) || last.text.startsWith(MESSAGE_HEADER_PREFIX))
  ) {
    return cutBeforeLeak(text, lines, lastNonEmpty - 1);
  }

  return text;
}
