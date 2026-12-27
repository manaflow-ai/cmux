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
const OPEN_TAG = "<SYSTEM_MESSAGE>";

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
    line.startsWith("[Message] ") &&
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
/// role header (and any partial `<SYSTEM_MESSAGE>` preamble prefix right after it) so it does not
/// flash for a frame before the next chunk confirms the leaked turn. Once streaming ends, callers
/// pass the full text without holding back.
export function holdLeakedSystemMessageTail(text: string): string {
  if (!text) return text;
  const tailWindowStart = Math.max(0, text.length - (PREAMBLE.length + 16));
  const userPos = text.lastIndexOf("user", text.length);
  if (userPos < tailWindowStart) return text;
  const lines = scanLines(text);
  // Drop trailing empty lines after a lone `user` line (e.g. `...\n\nuser\n`).
  let lastNonEmpty = lines.length - 1;
  while (lastNonEmpty >= 0 && lines[lastNonEmpty]!.text === "") lastNonEmpty -= 1;
  if (lastNonEmpty < 0) return text;
  const last = lines[lastNonEmpty]!;
  if (last.inFence) return text;
  if (last.text === "user" && (lastNonEmpty === 0 || lines[lastNonEmpty - 1]!.text.trim() === "")) {
    return cutBeforeLeak(text, lines, lastNonEmpty);
  }
  if (
    lastNonEmpty > 0 &&
    !lines[lastNonEmpty - 1]!.inFence &&
    lines[lastNonEmpty - 1]!.text === "user" &&
    (lastNonEmpty - 1 === 0 || lines[lastNonEmpty - 2]!.text.trim() === "") &&
    (PREAMBLE.startsWith(last.text) || OPEN_TAG.startsWith(last.text))
  ) {
    return cutBeforeLeak(text, lines, lastNonEmpty);
  }
  return text;
}
