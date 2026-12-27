// What a tool call's result says, without the JSON a harness wrapped it in. Harnesses hand the pane
// a tool's result as text, and that text is often the protocol's envelope rather than the result:
// an MCP result (`{"content":[{"type":"text","text":"…"}]}`), a bare list of content blocks, a
// JSON-RPC style `{"result": …, "error": null}`, or Codex's function output
// (`{"output":"…","metadata":{"exit_code":0}}`), with JSON text again inside the text. The opened
// call shows the result itself: its text, as Markdown when it is Markdown, then what the envelope
// held besides (a block that is not text, structured content, an error's data) as the JSON it is.
// Any other JSON is pretty-printed, never one long raw line, and JSON a tool really returned on
// lines (a JSON file it read) stays as it was printed.

/// What the opened call draws.
export type ToolResult = {
  /// The text to show: the result's text, or JSON.
  text: string;
  /// How to draw it: JSON (a code block), Markdown, or plain text.
  lang: "json" | "markdown" | "text";
};

export type ToolResultOptions = {
  /// A web reader may return prose without Markdown punctuation. It still gets the readable
  /// renderer; JSON and line-oriented logs remain mono even when the caller opts in.
  markdown?: boolean;
  kind?: string;
  title?: string;
  description?: string;
};

/// Outputs longer than this are shown as they are: parsing them would stall the pane.
const MAX_PARSE_CHARS = 2_000_000;
/// Envelopes inside envelopes (JSON text in a text block that is itself a result) are peeled this deep.
const MAX_DEPTH = 6;
/// The most images a call's envelope gives its strip (toolImages.ts): with more, they all stay JSON.
export const MAX_TOOL_IMAGES = 4;
/// The largest image block shown (its base64 text), as for a call's ACP image blocks (direct.ts).
const MAX_IMAGE_CHARS = 8 * 1024 * 1024;
/// JSON nested deeper than this is shown as printed: indenting it would grow it by its depth squared.
const MAX_PRETTY_DEPTH = 64;

const WS_CHAR_RE = /\s/;

function isWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
  if (c < 160) return false;
  return WS_CHAR_RE.test(text[index]!);
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function startsWithJsonContainer(text: string): boolean {
  const len = text.length;
  let i = 0;
  while (i < len && isWsAt(text, i)) i += 1;
  if (i >= len) return false;
  const c = text.charCodeAt(i);
  return c === 123 || c === 91;
}

/// `text` parsed as JSON when it is an object or an array, else undefined.
export function parseJSONValue(text: string | undefined): unknown {
  if (!text || text.length > MAX_PARSE_CHARS || !startsWithJsonContainer(text)) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

/// Whether every own key of `value` is in `keys`.
function onlyKeys(value: Record<string, unknown>, keys: ReadonlySet<string>): boolean {
  for (const key in value) {
    if (Object.hasOwn(value, key) && !keys.has(key)) return false;
  }
  return true;
}

type Block = Record<string, unknown>;

const TEXT_BLOCK_KEYS = new Set(["type", "annotations", "_meta", "text"]);
const MEDIA_BLOCK_KEYS = new Set(["type", "annotations", "_meta", "data", "mimeType"]);
const RESOURCE_BLOCK_KEYS = new Set(["type", "annotations", "_meta", "resource"]);
const RESOURCE_LINK_BLOCK_KEYS = new Set([
  "type",
  "annotations",
  "_meta",
  "uri",
  "name",
  "title",
  "description",
  "mimeType",
  "size",
]);
const CONTENT_BLOCK_KEYS = new Set(["type", "annotations", "_meta", "content"]);
const RESOURCE_INNER_KEYS = new Set(["uri", "text", "mimeType"]);
const MCP_RESULT_KEYS = new Set(["content", "structuredContent", "isError", "_meta"]);
const JSONRPC_KEYS = new Set(["result", "error", "_meta", "id", "jsonrpc"]);
const JSONRPC_ERROR_KEYS = new Set(["code", "data"]);
const CODEX_KEYS = new Set(["output", "metadata"]);

/// MCP and ACP content blocks (`ContentBlock`, and ACP's `content` wrapper around one), each with
/// the field that holds its value and the fields it may carry. An object that names one of these
/// types but lacks its value or has other fields (Notion's rich text `{"type":"text","text":{…}}`)
/// is a tool's own JSON, not an envelope.
const BLOCKS: Record<string, { value: (block: Block, depth: number) => boolean; keys: ReadonlySet<string> }> = {
  text: { value: (block) => typeof block.text === "string", keys: TEXT_BLOCK_KEYS },
  image: {
    value: (block) => typeof block.data === "string" && typeof block.mimeType === "string",
    keys: MEDIA_BLOCK_KEYS,
  },
  audio: {
    value: (block) => typeof block.data === "string" && typeof block.mimeType === "string",
    keys: MEDIA_BLOCK_KEYS,
  },
  resource: {
    value: (block) => isRecord(block.resource) && typeof block.resource.uri === "string",
    keys: RESOURCE_BLOCK_KEYS,
  },
  resource_link: {
    value: (block) => typeof block.uri === "string",
    keys: RESOURCE_LINK_BLOCK_KEYS,
  },
  content: { value: (block, depth) => isBlock(block.content, depth + 1), keys: CONTENT_BLOCK_KEYS },
};

function isBlock(value: unknown, depth = 0): value is Block {
  if (depth > MAX_DEPTH || !isRecord(value) || typeof value.type !== "string" || !Object.hasOwn(BLOCKS, value.type))
    return false;
  const shape = BLOCKS[value.type]!;
  return shape.value(value, depth) && onlyKeys(value, shape.keys);
}

const isBlocks = (value: unknown): value is Block[] =>
  Array.isArray(value) && value.length > 0 && value.every((entry) => isBlock(entry));

/// An envelope's parts: its texts, and what it holds besides (`rest`: a block that is not text,
/// structured content, an error's data), which shows after the text as the JSON it is. `images`:
/// its image blocks as data URLs, each once, when they all go to the call's strip instead.
type Peeled = { texts: string[]; rest: unknown[]; images?: string[] };

type ImageScan = { sources: Set<string>; invalid: boolean };

function imageSource(block: Block): string {
  return `data:${String(block.mimeType)};base64,${String(block.data)}`;
}

/// Collect every image in an envelope, including envelopes nested in text, JSON-RPC results, and
/// Codex output. One bad image or too many distinct images vetoes the whole strip, so the text and
/// the strip always agree.
function scanImages(value: unknown, depth: number, scan: ImageScan): boolean {
  if (depth > MAX_DEPTH) return false;
  if (isBlocks(value) || isBlock(value)) {
    const blocks = (Array.isArray(value) ? value : [value]) as Block[];
    for (let i = 0; i < blocks.length; i += 1) scanBlockImages(blocks[i]!, depth, scan);
    return true;
  }
  if (!isRecord(value)) return false;
  if (
    Array.isArray(value.content) &&
    (value.content.length === 0 || isBlocks(value.content)) &&
    onlyKeys(value, MCP_RESULT_KEYS)
  ) {
    const blocks = value.content as Block[];
    for (let i = 0; i < blocks.length; i += 1) scanBlockImages(blocks[i]!, depth, scan);
    return true;
  }
  if (("result" in value || "error" in value) && onlyKeys(value, JSONRPC_KEYS)) {
    if (value.error !== undefined && value.error !== null) return true;
    const result = value.result;
    if (result !== undefined && result !== null) {
      if (typeof result === "string") scanNestedText(result, depth + 1, scan);
      else scanImages(result, depth + 1, scan);
    }
    return true;
  }
  if (typeof value.output === "string" && "metadata" in value && onlyKeys(value, CODEX_KEYS)) {
    scanNestedText(value.output, depth + 1, scan);
    return true;
  }
  return false;
}

function scanNestedText(text: string, depth: number, scan: ImageScan) {
  const nested = parseJSONValue(text);
  if (nested === undefined) return;
  // A nested envelope with an unsafe number must stay byte-for-byte text, including its images.
  if (losesNumbers(text)) {
    if (peelEnvelope(nested)) scan.invalid = true;
    return;
  }
  scanImages(nested, depth, scan);
}

function isSupportedImageMime(mimeType: string): boolean {
  return mimeType === "image/png" || mimeType === "image/jpeg" || mimeType === "image/gif" || mimeType === "image/webp";
}

function scanBlockImages(block: Block, depth: number, scan: ImageScan) {
  if (block.type === "content") {
    scanBlockImages(block.content as Block, depth + 1, scan);
    return;
  }
  if (block.type === "image") {
    const { data, mimeType } = block as { data: string; mimeType: string };
    if (!isSupportedImageMime(mimeType) || data.length > MAX_IMAGE_CHARS) {
      scan.invalid = true;
      return;
    }
    scan.sources.add(imageSource(block));
    if (scan.sources.size > MAX_TOOL_IMAGES) scan.invalid = true;
    return;
  }
  if (block.type === "text") scanNestedText(block.text as string, depth + 1, scan);
}

function imageStrip(value: unknown): Set<string> {
  const scan: ImageScan = { sources: new Set(), invalid: false };
  scanImages(value, 0, scan);
  return scan.invalid ? new Set() : scan.sources;
}

/// The image blocks among `blocks` as data URLs, each once, when every one can go to the call's
/// strip: a PNG, JPEG, GIF or WebP under the size cap, at most `MAX_TOOL_IMAGES` different ones.
/// Otherwise undefined, and every one stays JSON, as when the envelope holds no image.
function stripImages(blocks: Block[], allowed: ReadonlySet<string>): string[] {
  if (allowed.size === 0) return [];
  const images = new Set<string>();
  for (let i = 0; i < blocks.length; i += 1) {
    let block = blocks[i]!;
    while (block.type === "content") block = block.content as Block;
    if (block.type === "image") {
      const source = imageSource(block);
      if (allowed.has(source)) images.add(source);
    }
  }
  return [...images];
}

/// One block's text (a text resource's after its URI), nothing for an image in the strip, or the
/// block itself as JSON.
function peelBlock(block: Block, into: Peeled, imageSet?: ReadonlySet<string>) {
  if (block.type === "content") return peelBlock(block.content as Block, into, imageSet);
  if (
    block.type === "image" &&
    (imageSet
      ? imageSet.has(imageSource(block))
      : Boolean(into.images?.length && into.images.includes(imageSource(block))))
  ) {
    return;
  }
  const resource = block.resource as Record<string, unknown> | undefined;
  if (block.type === "text") into.texts.push(block.text as string);
  else if (block.type === "resource" && typeof resource?.text === "string" && onlyKeys(resource, RESOURCE_INNER_KEYS))
    into.texts.push(`${resource.uri as string}\n${resource.text}`);
  else into.rest.push(block);
}

/// The index of the text block that repeats `structured` (MCP asks a tool to send its structured
/// content as text too), or -1. A text holding a number a double rounds is never a repeat: parsed,
/// it could match a structured copy that lost the digit, and the text is the exact one.
function repeated(texts: string[], structured: unknown): number {
  if (texts.length === 0 || !printable(structured)) return -1;
  let printed: string | undefined;
  for (let i = 0; i < texts.length; i += 1) {
    const text = texts[i]!;
    if (losesNumbers(text)) continue;
    const parsed = parseJSONValue(text);
    if (parsed === undefined) continue;
    printed ??= JSON.stringify(structured);
    if (JSON.stringify(parsed) === printed) return i;
  }
  return -1;
}

const says = (peeled: Peeled) => peeled.texts.some((text) => text.trim());

/// The parts of `value` when it is an envelope a harness wrapped a result in, else undefined.
/// `images`: the approved image sources that may go to the call's strip, including envelopes nested
/// in text, JSON-RPC results, and Codex output.
export function peelEnvelope(value: unknown, depth = 0, images?: ReadonlySet<string>): Peeled | undefined {
  if (depth > MAX_DEPTH) return undefined;
  // A list of content blocks, or one block. Blocks with no text to read (audio alone) stay JSON.
  if (isBlocks(value) || isBlock(value)) {
    const blocks = Array.isArray(value) ? value : [value];
    const stripped = images ? stripImages(blocks, images) : undefined;
    const imageSet = stripped && stripped.length > 4 ? new Set(stripped) : undefined;
    const peeled: Peeled = {
      texts: [],
      rest: [],
      images: stripped,
    };
    for (let i = 0; i < blocks.length; i += 1) peelBlock(blocks[i]!, peeled, imageSet);
    return says(peeled) || Boolean(peeled.images?.length) ? peeled : undefined;
  }
  if (!isRecord(value)) return undefined;
  // An MCP `CallToolResult`: its blocks, then its structured content as JSON. A text block that
  // repeats the structured content gives way to it, so the payload shows once, never peeled again.
  if (
    Array.isArray(value.content) &&
    (value.content.length === 0 || isBlocks(value.content)) &&
    onlyKeys(value, MCP_RESULT_KEYS)
  ) {
    const blocks = value.content as Block[];
    const stripped = images ? stripImages(blocks, images) : undefined;
    const imageSet = stripped && stripped.length > 4 ? new Set(stripped) : undefined;
    const peeled: Peeled = {
      texts: [],
      rest: [],
      images: stripped,
    };
    for (let i = 0; i < blocks.length; i += 1) peelBlock(blocks[i]!, peeled, imageSet);
    const structured = value.structuredContent;
    if (structured !== undefined && structured !== null) {
      const index = repeated(peeled.texts, structured);
      if (index >= 0) peeled.texts.splice(index, 1);
      peeled.rest.push(structured);
    }
    return peeled;
  }
  // A JSON-RPC style result: `{"result": …, "error": null}`.
  if (("result" in value || "error" in value) && onlyKeys(value, JSONRPC_KEYS)) {
    const error = value.error;
    if (error !== undefined && error !== null) {
      if (typeof error === "string") return { texts: [error], rest: [] };
      if (!isRecord(error) || typeof error.message !== "string") return { texts: [], rest: [error] };
      // The message reads as text. A JSON-RPC error (`code`, `message`, `data`) follows with its
      // data; any other error (a REST API's `status`, `details`) with everything but its message.
      const { message, ...others } = error;
      if (!onlyKeys(others, JSONRPC_ERROR_KEYS)) return { texts: [message], rest: [others] };
      // A `data` the error names, even null, follows it: only an absent one is left out.
      return {
        texts: [message],
        rest: "data" in error && error.data !== undefined ? [error.data] : [],
      };
    }
    const result = value.result;
    if (result === undefined || result === null) return { texts: [], rest: [] };
    if (typeof result === "string") return { texts: [result], rest: [] };
    return peelEnvelope(result, depth + 1, images) ?? { texts: [], rest: [result] };
  }
  // Codex's function call output: `{"output": "…", "metadata": {"exit_code": 0, …}}`.
  if (typeof value.output === "string" && "metadata" in value && onlyKeys(value, CODEX_KEYS))
    return { texts: [value.output], rest: [] };
  return undefined;
}

/// Whether `printed` is how a harness passes an envelope on: one line (`JSON.stringify`). JSON
/// printed on lines is a tool's own text (a file it read), which is never taken apart.
export const oneLine = (printed: string): boolean => {
  const firstNl = printed.indexOf("\n");
  if (firstNl < 0) return true;
  const len = printed.length;
  const first = printed.charCodeAt(0);
  const last = printed.charCodeAt(len - 1);
  if (first > 32 && first < 127 && last > 32 && last < 127) return false;
  let start = 0;
  while (start < len && isWsAt(printed, start)) start += 1;
  let end = len;
  while (end > start && isWsAt(printed, end - 1)) end -= 1;
  if (firstNl >= start && firstNl < end) return false;
  const nl = printed.indexOf("\n", start);
  return nl < 0 || nl >= end;
};

function deeperThan(value: unknown, limit: number): boolean {
  if (limit < 0) return true;
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      if (deeperThan(value[i], limit - 1)) return true;
    }
    return false;
  }
  if (isRecord(value)) {
    for (const key in value) {
      if (Object.hasOwn(value, key) && deeperThan(value[key], limit - 1)) return true;
    }
    return false;
  }
  return false;
}

/// Whether `value` is shallow enough to indent (mcpCalls.ts asks before it prints a residual).
export const printable = (value: unknown) => !deeperThan(value, MAX_PRETTY_DEPTH);

const NUMBER = /^-?(\d+)(?:\.(\d+))?(?:[eE]([+-]?\d+))?$/;

/// A number's decimal value as `<significant digits>e<point>`, the same for every spelling of one
/// value (`1.50`, `15e-1`), or undefined for what is not a finite number.
function decimal(spelled: string): string | undefined {
  const match = NUMBER.exec(spelled);
  if (!match) return undefined;
  let digits = match[1]! + (match[2] ?? "");
  let point = match[1]!.length + Number(match[3] ?? 0);
  const leading = digits.length - digits.replace(/^0+/, "").length;
  digits = digits.slice(leading).replace(/0+$/, "");
  point -= leading;
  const sign = spelled.startsWith("-") ? "-" : "";
  // Negative zero keeps its sign: JSON.stringify prints -0 as 0, so it reads as a number that changes.
  return digits ? `${sign}${digits}e${point}` : `${sign}0`;
}

/// Whether `printed` JSON holds a number a double cannot hold exactly (a 64-bit ID
/// `9007199254740993`, a decimal `10.000000000000001`): parsed and printed again, it would change.
export function losesNumbers(printed: string): boolean {
  const len = printed.length;
  let nextBackslash = printed.indexOf("\\");
  let i = 0;
  while (i < len) {
    const ch = printed.charCodeAt(i);
    if (ch === 34) {
      // Skip JSON string literal matching /"(?:[^"\\]|\\.)*"/.
      const q = printed.indexOf('"', i + 1);
      if (q < 0) {
        i += 1;
        continue;
      }
      if (nextBackslash >= 0 && nextBackslash < i + 1) {
        nextBackslash = printed.indexOf("\\", i + 1);
      }
      if (nextBackslash < 0 || nextBackslash > q) {
        i = q + 1;
        continue;
      }
      let j = nextBackslash;
      let closed = false;
      while (j < len) {
        const c = printed.charCodeAt(j);
        if (c === 92) {
          const next = j + 1 < len ? printed.charCodeAt(j + 1) : -1;
          if (next < 0 || next === 10 || next === 13 || next === 0x2028 || next === 0x2029) break;
          j += 2;
        } else if (c === 34) {
          i = j + 1;
          closed = true;
          break;
        } else {
          j += 1;
        }
      }
      if (!closed) i += 1;
      continue;
    }
    const isNeg = ch === 45;
    if (
      (isNeg && i + 1 < len && printed.charCodeAt(i + 1) >= 48 && printed.charCodeAt(i + 1) <= 57) ||
      (ch >= 48 && ch <= 57)
    ) {
      const start = i;
      let j = isNeg ? i + 1 : i;
      let firstNonZero = -1;
      while (j < len) {
        const c = printed.charCodeAt(j);
        if (c < 48 || c > 57) break;
        if (firstNonZero < 0 && c !== 48) firstNonZero = j;
        j += 1;
      }
      const intEnd = j;
      let hasFrac = false;
      if (j + 1 < len && printed.charCodeAt(j) === 46) {
        const nextDigit = printed.charCodeAt(j + 1);
        if (nextDigit >= 48 && nextDigit <= 57) {
          hasFrac = true;
          j += 2;
          while (j < len) {
            const c = printed.charCodeAt(j);
            if (c < 48 || c > 57) break;
            j += 1;
          }
        }
      }
      let hasExp = false;
      if (j < len) {
        const e = printed.charCodeAt(j);
        if (e === 101 || e === 69) {
          let k = j + 1;
          if (k < len) {
            const s = printed.charCodeAt(k);
            if (s === 43 || s === 45) k += 1;
          }
          if (k < len) {
            const d = printed.charCodeAt(k);
            if (d >= 48 && d <= 57) {
              hasExp = true;
              j = k + 1;
              while (j < len) {
                const c = printed.charCodeAt(j);
                if (c < 48 || c > 57) break;
                j += 1;
              }
            }
          }
        }
      }
      if (!hasFrac && !hasExp) {
        if (firstNonZero < 0) {
          if (isNeg) return true;
          i = j;
          continue;
        }
        if (intEnd - firstNonZero <= 15) {
          i = j;
          continue;
        }
      }
      const spelled = printed.slice(start, j);
      if (decimal(spelled) !== decimal(String(Number(spelled)))) return true;
      i = j;
      continue;
    }
    i += 1;
  }
  return false;
}

/// Results longer than this stay plain text: Markdown is for a result someone reads.
const MAX_MARKDOWN_CHARS = 20_000;

function isWordChar(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 95;
}

function isIdentStart(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c === 95;
}

function isDigit(c: number): boolean {
  return c >= 48 && c <= 57;
}

function isLineWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || c === 9 || c === 13 || c === 11 || c === 12;
  if (c < 160) return false;
  return WS_CHAR_RE.test(text[index]!);
}

function matchLowerWord(text: string, pos: number, end: number, word: string): boolean {
  const wlen = word.length;
  if (pos + wlen > end) return false;
  for (let i = 0; i < wlen; i += 1) {
    const c = text.charCodeAt(pos + i);
    const lower = c >= 65 && c <= 90 ? c + 32 : c;
    if (lower !== word.charCodeAt(i)) return false;
  }
  return true;
}

function matchExact(text: string, pos: number, end: number, word: string): boolean {
  const wlen = word.length;
  if (pos + wlen > end) return false;
  for (let i = 0; i < wlen; i += 1) {
    if (text.charCodeAt(pos + i) !== word.charCodeAt(i)) return false;
  }
  return true;
}

function openingFenceRange(text: string, start: number, end: number): { target: number; minLen: number } | undefined {
  let i = start;
  const maxSpace = Math.min(start + 3, end);
  while (i < maxSpace && text.charCodeAt(i) === 32) i += 1;
  if (i + 3 > end) return undefined;
  const target = text.charCodeAt(i);
  if (target !== 96 && target !== 126) return undefined;
  const fStart = i;
  while (i < end && text.charCodeAt(i) === target) i += 1;
  const minLen = i - fStart;
  return minLen >= 3 ? { target, minLen } : undefined;
}

function closesToolFenceRange(text: string, start: number, end: number, target: number, minLen: number): boolean {
  if (end - start < minLen) return false;
  let i = start;
  const maxSpace = Math.min(start + 3, end);
  while (i < maxSpace && text.charCodeAt(i) === 32) i += 1;
  const fStart = i;
  while (i < end && text.charCodeAt(i) === target) i += 1;
  if (i - fStart < minLen) return false;
  while (i < end) {
    if (!isLineWsAt(text, i)) return false;
    i += 1;
  }
  return true;
}

/// `text` without the contents of its closed fenced code blocks, so a snippet a Markdown document
/// quotes (a fenced `const` or `import`) is not read as the result being source. An unclosed fence
/// keeps its lines: a file that merely starts with backticks is still checked as code.
function outsideFences(text: string): string {
  if (text.indexOf("```") < 0 && text.indexOf("~~~") < 0) return text;
  const len = text.length;
  let chunks: string[] | undefined;
  let keepStart = 0;
  let pos = 0;
  while (pos <= len) {
    const nl = text.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl;
    const open = openingFenceRange(text, pos, lineEnd);
    if (open && nl >= 0) {
      let scanPos = nl + 1;
      let closedAfter = -1;
      while (scanPos <= len) {
        const cNl = text.indexOf("\n", scanPos);
        const cEnd = cNl < 0 ? len : cNl;
        if (closesToolFenceRange(text, scanPos, cEnd, open.target, open.minLen)) {
          closedAfter = cNl < 0 ? len + 1 : cNl + 1;
          break;
        }
        if (cNl < 0) break;
        scanPos = cNl + 1;
      }
      if (closedAfter >= 0) {
        if (!chunks) chunks = [];
        if (pos > keepStart) {
          // Preceding kept text ends at `pos - 1` (right before the `\n` preceding this fence line).
          chunks.push(text.slice(keepStart, pos - 1));
        }
        keepStart = closedAfter;
        pos = closedAfter;
        continue;
      }
    }
    if (nl < 0) break;
    pos = nl + 1;
  }
  if (!chunks) return text;
  if (keepStart <= len) chunks.push(text.slice(keepStart));
  return chunks.join("\n");
}

function matchLevelWord(text: string, pos: number, end: number): number {
  const c = text.charCodeAt(pos);
  const lo = c >= 65 && c <= 90 ? c + 32 : c;
  if (lo === 100 && matchLowerWord(text, pos, end, "debug")) return pos + 5;
  if (lo === 105 && matchLowerWord(text, pos, end, "info")) return pos + 4;
  if (lo === 119 && matchLowerWord(text, pos, end, "warn")) return pos + 4;
  if (lo === 101 && matchLowerWord(text, pos, end, "error")) return pos + 5;
  if (lo === 116 && matchLowerWord(text, pos, end, "trace")) return pos + 5;
  return -1;
}

function matchCountKeyword(text: string, pos: number, end: number): number {
  const c = text.charCodeAt(pos);
  const lo = c >= 65 && c <= 90 ? c + 32 : c;
  if (lo === 108 && matchLowerWord(text, pos, end, "line")) return pos + 4;
  if (lo === 114 && matchLowerWord(text, pos, end, "row")) return pos + 3;
  if (lo === 99 && matchLowerWord(text, pos, end, "chunk")) return pos + 5;
  if (lo === 115 && matchLowerWord(text, pos, end, "step")) return pos + 4;
  if (lo === 116 && matchLowerWord(text, pos, end, "test")) return pos + 4;
  if (lo === 112 && matchLowerWord(text, pos, end, "pass")) return pos + 4;
  if (lo === 102 && matchLowerWord(text, pos, end, "fail")) return pos + 4;
  return -1;
}

function isTwoDigits(text: string, pos: number, end: number): boolean {
  return pos + 2 <= end && isDigit(text.charCodeAt(pos)) && isDigit(text.charCodeAt(pos + 1));
}

function isFourDigits(text: string, pos: number, end: number): boolean {
  return (
    pos + 4 <= end &&
    isDigit(text.charCodeAt(pos)) &&
    isDigit(text.charCodeAt(pos + 1)) &&
    isDigit(text.charCodeAt(pos + 2)) &&
    isDigit(text.charCodeAt(pos + 3))
  );
}

/// Zero-regex matcher for LOG_LINE regexes on `text[start..end)` (no `\n` inside).
function isLogLineRange(text: string, start: number, end: number): boolean {
  let i = start;
  while (i < end && isLineWsAt(text, i)) i += 1;
  if (i >= end) return false;
  const first = text.charCodeAt(i);

  // Rule 1 & 2 (bracketed): /^\s*\[(?:debug|info|warn|error|trace)\]/i
  // and /^\s*(?:\[[^\]]+\]\s*)?(?:debug|info|warn|error|trace)\b/i
  if (first === 91) {
    const lvlEnd = matchLevelWord(text, i + 1, end);
    if (lvlEnd >= 0 && lvlEnd < end && text.charCodeAt(lvlEnd) === 93) return true;
    const rb = text.indexOf("]", i + 1);
    if (rb > i + 1 && rb < end) {
      let j = rb + 1;
      while (j < end && isLineWsAt(text, j)) j += 1;
      if (j < end) {
        const afterLvl = matchLevelWord(text, j, end);
        if (afterLvl >= 0 && (afterLvl >= end || !isWordChar(text.charCodeAt(afterLvl)))) return true;
      }
    }
  } else {
    // Rule 2 (unbracketed): /^\s*(?:debug|info|warn|error|trace)\b/i
    const afterLvl = matchLevelWord(text, i, end);
    if (afterLvl >= 0 && (afterLvl >= end || !isWordChar(text.charCodeAt(afterLvl)))) return true;
  }

  // Rule 3: /^\s*(?:line|row|chunk|step|test|pass|fail)\s+\d+\b/i
  const afterCount = matchCountKeyword(text, i, end);
  if (afterCount >= 0 && afterCount < end && isLineWsAt(text, afterCount)) {
    let j = afterCount + 1;
    while (j < end && isLineWsAt(text, j)) j += 1;
    if (j < end && isDigit(text.charCodeAt(j))) {
      while (j < end && isDigit(text.charCodeAt(j))) j += 1;
      if (j >= end || !isWordChar(text.charCodeAt(j))) return true;
    }
  }

  // Rule 4: /^\s*\[?(?:\d{4}-\d{2}-\d{2}[T ])?\d{2}:\d{2}:\d{2}(?:[.,]\d+)?(?:Z|[+-]\d{2}:?\d{2})?\]?\s/
  let t = first === 91 ? i + 1 : i;
  if (t < end && isDigit(text.charCodeAt(t))) {
    if (
      isFourDigits(text, t, end) &&
      t + 11 <= end &&
      text.charCodeAt(t + 4) === 45 &&
      isTwoDigits(text, t + 5, end) &&
      text.charCodeAt(t + 7) === 45 &&
      isTwoDigits(text, t + 8, end) &&
      (text.charCodeAt(t + 10) === 84 || text.charCodeAt(t + 10) === 32)
    ) {
      t += 11;
    }
    if (
      isTwoDigits(text, t, end) &&
      t + 8 <= end &&
      text.charCodeAt(t + 2) === 58 &&
      isTwoDigits(text, t + 3, end) &&
      text.charCodeAt(t + 5) === 58 &&
      isTwoDigits(text, t + 6, end)
    ) {
      t += 8;
      if (t + 1 < end && (text.charCodeAt(t) === 46 || text.charCodeAt(t) === 44) && isDigit(text.charCodeAt(t + 1))) {
        t += 2;
        while (t < end && isDigit(text.charCodeAt(t))) t += 1;
      }
      if (t < end) {
        const tz = text.charCodeAt(t);
        if (tz === 90) {
          t += 1;
        } else if (tz === 43 || tz === 45) {
          if (isTwoDigits(text, t + 1, end)) {
            let k = t + 3;
            if (k < end && text.charCodeAt(k) === 58) k += 1;
            if (isTwoDigits(text, k, end)) t = k + 2;
          }
        }
      }
      if (t < end && text.charCodeAt(t) === 93) t += 1;
      if (t < end && isLineWsAt(text, t)) return true;
    }
  }

  return false;
}

/// Zero-regex matcher for LOG_FRAME: /^\s*(?:at\s|Caused by:|\.\.\.)/
function isLogFrameRange(text: string, start: number, end: number): boolean {
  let i = start;
  while (i < end && isLineWsAt(text, i)) i += 1;
  if (i >= end) return false;
  const c = text.charCodeAt(i);
  if (c === 97) {
    return i + 2 < end && text.charCodeAt(i + 1) === 116 && isLineWsAt(text, i + 2);
  }
  if (c === 67) return matchExact(text, i, end, "Caused by:");
  if (c === 46) return i + 2 < end && text.charCodeAt(i + 1) === 46 && text.charCodeAt(i + 2) === 46;
  return false;
}

function isBlankRange(text: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    if (!isLineWsAt(text, i)) return false;
  }
  return true;
}

/// Log output: the first line is a log line, every other line is one, a frame, or indented detail,
/// and at least half are log lines or frames, so Markdown with indented code is not read as a log.
function isLog(text: string): boolean {
  const len = text.length;
  let pos = 0;
  let firstStart = -1;
  let firstEnd = -1;
  while (pos <= len) {
    const nl = text.indexOf("\n", pos);
    const end = nl < 0 ? len : nl;
    const lineStart = pos;
    pos = nl < 0 ? len + 1 : nl + 1;
    if (!isBlankRange(text, lineStart, end)) {
      firstStart = lineStart;
      firstEnd = end;
      break;
    }
  }
  if (firstStart < 0) return false;
  if (!isLogLineRange(text, firstStart, firstEnd)) return false;
  let total = 1;
  let logged = 1;
  while (pos <= len) {
    const nl = text.indexOf("\n", pos);
    const end = nl < 0 ? len : nl;
    const lineStart = pos;
    pos = nl < 0 ? len + 1 : nl + 1;
    if (isBlankRange(text, lineStart, end)) continue;
    total += 1;
    if (isLogLineRange(text, lineStart, end) || isLogFrameRange(text, lineStart, end)) logged += 1;
    else if (!isLineWsAt(text, lineStart)) return false;
  }
  return logged * 2 >= total;
}

const CODE_DECL_WORDS = new Set([
  "from",
  "import",
  "def",
  "class",
  "const",
  "let",
  "var",
  "function",
  "return",
  "if",
  "for",
  "while",
  "try",
  "except",
  "async",
  "await",
  "export",
]);

/// Zero-regex single-pass check for CODE_DECLARATION, CODE_ASSIGNMENT, and DUNDER.
function hasCodeOrDunder(prose: string): boolean {
  const len = prose.length;
  // 1. Check DUNDER: /(?:^|[^\w])__\w+__(?=$|[^\w])/
  let du = prose.indexOf("__");
  while (du >= 0) {
    if (du === 0 || !isWordChar(prose.charCodeAt(du - 1))) {
      let j = du + 2;
      while (j < len && isWordChar(prose.charCodeAt(j))) j += 1;
      // j - (du + 2) >= 3 means at least one \w plus trailing __ (Wait: __w+__ where \w+ ends before __)
      if (j - du >= 5 && prose.charCodeAt(j - 1) === 95 && prose.charCodeAt(j - 2) === 95) {
        if (j >= len || !isWordChar(prose.charCodeAt(j))) return true;
      }
      du = prose.indexOf("__", j > du + 2 ? j : du + 2);
    } else {
      du = prose.indexOf("__", du + 2);
    }
  }

  // 2. Check CODE_DECLARATION and CODE_ASSIGNMENT line-by-line (note /^\s*.../m skips leading \s
  // including blank lines, which starting from each line's first non-ws char covers identically).
  let pos = 0;
  while (pos <= len) {
    const nl = prose.indexOf("\n", pos);
    const end = nl < 0 ? len : nl;
    let i = pos;
    while (i < end && isLineWsAt(prose, i)) i += 1;
    if (i < end) {
      const c = prose.charCodeAt(i);
      if (c === 35) {
        // `#!\b`: `!` is non-word, so `\b` matches iff next char is a word char.
        if (i + 2 < len && prose.charCodeAt(i + 1) === 33 && isWordChar(prose.charCodeAt(i + 2))) return true;
      } else if (isIdentStart(c)) {
        let j = i + 1;
        while (j < end && isWordChar(prose.charCodeAt(j))) j += 1;
        const wordLen = j - i;
        if (wordLen >= 2 && wordLen <= 8 && CODE_DECL_WORDS.has(prose.slice(i, j))) {
          return true;
        }
        // CODE_ASSIGNMENT: /^\s*[A-Za-z_]\w*\s*=\s*[^=]/m (note \s* and [^=] may cross `\n`)
        let k = j;
        while (k < len && isWsAt(prose, k)) k += 1;
        if (k < len && prose.charCodeAt(k) === 61) {
          k += 1;
          while (k < len && isWsAt(prose, k)) k += 1;
          if (k < len && prose.charCodeAt(k) !== 61) return true;
        }
      }
    }
    if (nl < 0) break;
    pos = nl + 1;
  }
  return false;
}

/// Zero-regex check for MARKDOWN:
/// /^(?:#{1,6} \S|```|\s*(?:[-*+]|\d+\.) \S|\|.*\|\s*$|> \S|.*(?:\*\*[^*\n]+\*\*|\*[^*\n]+\*).*)/m
function hasMarkdownSyntax(text: string): boolean {
  const len = text.length;
  let pos = 0;
  while (pos <= len) {
    const nl = text.indexOf("\n", pos);
    const end = nl < 0 ? len : nl;
    if (pos < end) {
      const c0 = text.charCodeAt(pos);
      // Heading: #{1,6} \S
      if (c0 === 35) {
        let j = pos;
        while (j < end && j - pos < 6 && text.charCodeAt(j) === 35) j += 1;
        if (j + 1 < end && text.charCodeAt(j) === 32 && !isLineWsAt(text, j + 1)) return true;
      } else if (c0 === 96) {
        // Fence: ```
        if (pos + 2 < end && text.charCodeAt(pos + 1) === 96 && text.charCodeAt(pos + 2) === 96) return true;
      } else if (c0 === 62) {
        // Blockquote: > \S
        if (pos + 2 < end && text.charCodeAt(pos + 1) === 32 && !isLineWsAt(text, pos + 2)) return true;
      } else if (c0 === 124) {
        // Table row: \|.*\|\s*$ (note `.` does not match `\r`, `\u2028`, `\u2029`)
        let r = end - 1;
        while (r > pos && isLineWsAt(text, r)) r -= 1;
        if (r > pos && text.charCodeAt(r) === 124) {
          let bad = false;
          for (let k = pos + 1; k < r; k += 1) {
            const ch = text.charCodeAt(k);
            if (ch === 13 || ch === 0x2028 || ch === 0x2029) {
              bad = true;
              break;
            }
          }
          if (!bad) return true;
        }
      }

      // List item: \s*(?:[-*+]|\d+\.) \S
      let i = pos;
      while (i < end && isLineWsAt(text, i)) i += 1;
      if (i < end) {
        const ci = text.charCodeAt(i);
        if (ci === 45 || ci === 42 || ci === 43) {
          if (i + 2 < end && text.charCodeAt(i + 1) === 32 && !isLineWsAt(text, i + 2)) return true;
        } else if (isDigit(ci)) {
          let j = i + 1;
          while (j < end && isDigit(text.charCodeAt(j))) j += 1;
          if (j + 2 < end && text.charCodeAt(j) === 46 && text.charCodeAt(j + 1) === 32 && !isLineWsAt(text, j + 2)) {
            return true;
          }
        }
      }

      // Emphasis: .*(?:\*\*[^*\n]+\*\*|\*[^*\n]+\*).* (equivalent to any `*` + non-`*` + `*` on line)
      const firstStar = text.indexOf("*", pos);
      if (firstStar >= 0 && firstStar < end) {
        let j = firstStar;
        while (j < end) {
          while (j < end && text.charCodeAt(j) === 42) j += 1;
          if (j >= end) break;
          // j points to a non-`*` char right after at least one `*`.
          const nextStar = text.indexOf("*", j + 1);
          if (nextStar >= 0 && nextStar < end) {
            // Ensure no \r / \u2028 / \u2029 if we matched across `.*`, wait: `[^*\n]` DOES match `\r`!
            // Only the leading/trailing `.*` on the line cannot cross `\r`, `\u2028`, `\u2029`.
            let hasCr = false;
            for (let k = pos; k < firstStar; k += 1) {
              const ch = text.charCodeAt(k);
              if (ch === 13 || ch === 0x2028 || ch === 0x2029) {
                hasCr = true;
                break;
              }
            }
            if (!hasCr) return true;
          }
          break;
        }
      }
    }
    if (nl < 0) break;
    pos = nl + 1;
  }
  return false;
}

const MARKDOWN_FALLBACK =
  /^(?:#{1,6} \S|```|\s*(?:[-*+]|\d+\.) \S|\|.*\|\s*$|> \S|.*(?:\*\*[^*\n]+\*\*|\*[^*\n]+\*).*)/m;
const CODE_DECLARATION_FALLBACK = new RegExp(
  String.raw`^\s*(?:#!|from|import|def|class|const|let|var|function|return|if|for|while|` +
    String.raw`try|except|async|await|export)\b`,
  "m",
);
const CODE_ASSIGNMENT_FALLBACK = /^\s*[A-Za-z_]\w*\s*=\s*[^=]/m;

function hasAltLineBreak(text: string): boolean {
  return text.includes("\r") || text.includes("\u2028") || text.includes("\u2029");
}

const MD_CACHE_GEN_LIMIT = 256;
// Cached value: 0 = not markdown even with web=true; 1 = markdown only when web=true; 2 = markdown always.
let mdCacheCurrent = new Map<string, number>();
let mdCachePrevious = new Map<string, number>();

function classifyMarkdown(text: string): number {
  if (isBlankRange(text, 0, text.length)) return 0;
  if (isLog(text)) return 0;
  const prose = outsideFences(text);
  if (hasAltLineBreak(prose)) {
    if (CODE_DECLARATION_FALLBACK.test(prose) || CODE_ASSIGNMENT_FALLBACK.test(prose)) return 0;
  }
  if (hasCodeOrDunder(prose)) return 0;
  const hasMd = hasAltLineBreak(text) ? MARKDOWN_FALLBACK.test(text) : hasMarkdownSyntax(text);
  return hasMd ? 2 : 1;
}

function setMdCache(text: string, state: number): void {
  if (mdCacheCurrent.size >= MD_CACHE_GEN_LIMIT) {
    mdCachePrevious = mdCacheCurrent;
    mdCacheCurrent = new Map<string, number>();
  }
  mdCacheCurrent.set(text, state);
}

function isMarkdownText(text: string, web = false): boolean {
  if (text.length > MAX_MARKDOWN_CHARS) return false;
  let state = mdCacheCurrent.get(text);
  if (state === undefined) {
    const prev = mdCachePrevious.get(text);
    if (prev !== undefined) {
      state = prev;
      setMdCache(text, state);
    } else {
      state = classifyMarkdown(text);
      setMdCache(text, state);
    }
  }
  return web ? state >= 1 : state === 2;
}

/// What an opened non-shell call shows of `output` (ToolRow.tsx), and what Find in Chat reads of it
/// (chatFind.ts), so both see one text. `clean` drops what a host injected into the result's text
/// (mcpCalls.ts `cleanText`), once it is out of its envelope. `strip`: whether the call's strip
/// shows its envelope's images (toolImages.ts `stripsEnvelopeImages`), so its text leaves them out.
export function toolResult(
  output: string,
  clean: (text: string) => string = identity,
  strip = false,
  options: ToolResultOptions = {},
): ToolResult {
  const { text, lang } = read(output, clean, strip);
  return formatResult({ text, lang }, options);
}

/// Text already cleaned by a caller (the MCP request/response reader): classify its format
/// without peeling or rewriting it again. All output surfaces share this one format rule.
export function formatToolText(text: string, options: ToolResultOptions = {}): ToolResult {
  return formatResult({ text, lang: parseJSONValue(text) === undefined ? "text" : "json" }, options);
}

function isWebReadTitle(title: string | undefined): boolean {
  if (!title) return false;
  const len = title.length;
  let i = 0;
  while (i < len && isWsAt(title, i)) i += 1;
  if (i >= len) return false;
  const c = title.charCodeAt(i);
  const lo = c >= 65 && c <= 90 ? c + 32 : c;
  if (lo === 102) {
    if (!matchLowerWord(title, i, len, "fetch")) return false;
    const next = i + 5;
    return next >= len || title.charCodeAt(next) === 58 || isWsAt(title, next);
  }
  if (lo === 119) {
    if (!matchLowerWord(title, i, len, "web")) return false;
    let j = i + 3;
    while (j < len) {
      const ch = title.charCodeAt(j);
      if (ch === 46 || ch === 95 || ch === 58 || ch === 45 || isWsAt(title, j)) {
        j += 1;
      } else {
        break;
      }
    }
    if (!matchLowerWord(title, j, len, "read")) return false;
    const next = j + 4;
    return next >= len || title.charCodeAt(next) === 58 || isWsAt(title, next);
  }
  return false;
}

function formatResult({ text, lang }: ToolResult, options: ToolResultOptions): ToolResult {
  if (lang === "json" || text.length > MAX_MARKDOWN_CHARS) return { text, lang };
  if (options.kind === "execute") return { text, lang: "text" };
  const webRead = options.markdown || options.kind === "fetch" || isWebReadTitle(options.title);
  return {
    text,
    lang: isMarkdownText(text, lang === "markdown" || webRead) ? "markdown" : "text",
  };
}

const identity = (text: string) => text;
type Read = ToolResult & { images: string[] };

function orderedImages(images: string[], allowed: ReadonlySet<string>): string[] {
  if (!allowed.size || !images.length) return images.length ? images : [];
  const present = images.length > 4 && allowed.size > 4 ? new Set(images) : undefined;
  const out: string[] = [];
  for (const source of allowed) {
    if (present ? present.has(source) : images.includes(source)) out.push(source);
  }
  return out;
}

function stripTrailingNewline(text: string): string {
  return text.length > 0 && text.charCodeAt(text.length - 1) === 10 ? text.slice(0, -1) : text;
}

function read(output: string, clean: (text: string) => string, strip: boolean): Read {
  const parsed = parseJSONValue(output);
  // Only an envelope the output is, as it came, gives its images to the strip, and never one holding
  // a number a double would change: that one shows as printed, its images included.
  if (parsed !== undefined) {
    const allowed = strip && !losesNumbers(output) ? imageStrip(parsed) : new Set<string>();
    return fromJSON(parsed, output, 0, clean, allowed);
  }
  // A host may have put its context around the JSON (a reminder after a result): read it again without.
  const cleaned = stripTrailingNewline(clean(output));
  const reparsed = cleaned === output ? undefined : parseJSONValue(cleaned);
  if (reparsed !== undefined) return fromJSON(reparsed, cleaned, 0, clean, new Set<string>());
  return { text: cleaned, lang: "text", images: [] };
}

function fromJSON(
  value: unknown,
  printed: string,
  depth: number,
  clean: (text: string) => string,
  allowed: ReadonlySet<string>,
): Read {
  let peeled = depth < MAX_DEPTH && oneLine(printed) ? peelEnvelope(value, 0, allowed) : undefined;
  // An envelope with nothing in it shows as the JSON it is, and so does one whose other parts
  // cannot be printed again unchanged (a number a double rounds, nesting too deep).
  if (peeled && !says(peeled) && !peeled.rest.length && !peeled.images?.length) peeled = undefined;
  if (peeled?.rest.length && (losesNumbers(printed) || !peeled.rest.every(printable))) peeled = undefined;
  // Its images, when the strip shows them: its text below leaves them out, so each shows once.
  let images = peeled?.images ?? [];
  if (peeled) {
    // A text block can itself hold an envelope while this envelope also has structured content.
    // Remove only a nested envelope that actually contributed approved strip images; ordinary JSON
    // text keeps its original spelling and formatting.
    const textParts = peeled.texts.map((part) => {
      const inner = parseJSONValue(part);
      if (inner === undefined) return part;
      const nested = fromJSON(inner, part, depth + 1, clean, allowed);
      if (!nested.images.length) return part;
      if (images.length === 0) {
        images = nested.images;
      } else {
        const existing = images.length > 4 ? new Set(images) : undefined;
        const prepended: string[] = [];
        for (let j = 0; j < nested.images.length; j += 1) {
          const image = nested.images[j]!;
          if (!(existing ? existing.has(image) : images.includes(image))) prepended.push(image);
        }
        if (prepended.length > 0) images = [...prepended, ...images];
      }
      return nested.text;
    });
    const text = stripTrailingNewline(clean(textParts.join("\n\n")));
    if (peeled.rest.length) {
      // Text, then what the envelope held besides, each as the JSON it is: the payload, not a wrapper.
      const rest = peeled.rest.map((part) => JSON.stringify(part, null, 2) ?? "");
      const lang = text.trim() ? "text" : "json";
      return {
        text: [text, ...rest].filter((part) => part.trim()).join("\n\n"),
        lang,
        images: orderedImages(images, allowed),
      };
    }
    // The text inside is JSON again: an envelope in an envelope, or a JSON result.
    const inner = parseJSONValue(text);
    if (inner !== undefined) {
      const nested = fromJSON(inner, text, depth + 1, clean, allowed);
      return { ...nested, images: orderedImages([...nested.images, ...images], allowed) };
    }
    // `toolResult` always passes this to `formatResult`, which runs `isMarkdownText` once,
    // and `envelopeImages` ignores `lang`. Returning `"text"` avoids running `isMarkdownText` twice.
    return { text, lang: "text", images: orderedImages(images, allowed) };
  }
  // JSON the tool returned. On one line it is indented, unless that would change it (a number a
  // double rounds) or it is nested too deep; printed on lines (a file it read) it stays as printed.
  const asPrinted = !oneLine(printed) || losesNumbers(printed) || deeperThan(value, MAX_PRETTY_DEPTH);
  return {
    text: asPrinted ? stripTrailingNewline(printed) : JSON.stringify(value, null, 2),
    lang: "json",
    images: [],
  };
}

const IMAGES_CACHE_GEN_LIMIT = 256;
let imagesCacheCurrent = new Map<string, string[]>();
let imagesCachePrevious = new Map<string, string[]>();

function getCachedImages(output: string): string[] | undefined {
  const cur = imagesCacheCurrent.get(output);
  if (cur !== undefined) return cur;
  const prev = imagesCachePrevious.get(output);
  if (prev !== undefined) {
    setCachedImages(output, prev);
    return prev;
  }
  return undefined;
}

function setCachedImages(output: string, images: string[]): void {
  if (imagesCacheCurrent.size >= IMAGES_CACHE_GEN_LIMIT) {
    imagesCachePrevious = imagesCacheCurrent;
    imagesCacheCurrent = new Map<string, string[]>();
  }
  imagesCacheCurrent.set(output, images);
}

/// The images the call's strip shows from its output's envelope, the ones `toolResult(output, …,
/// true)` leaves out of its text (which `clean` never changes). Kept for the last few outputs, so a
/// transcript re-render parses nothing again.
export function envelopeImages(output: string | undefined): string[] {
  if (!output) return [];
  // Fast reject: an envelope with approved image blocks must be single-line JSON containing
  // an image mime prefix (`"image/"` or escaped `"image\\/"`) or a `\u` escape, under MAX_PARSE_CHARS.
  if (
    output.length > MAX_PARSE_CHARS ||
    !startsWithJsonContainer(output) ||
    !oneLine(output) ||
    (output.indexOf("image/") < 0 && output.indexOf("image\\/") < 0 && output.indexOf("\\u") < 0)
  ) {
    return [];
  }
  const known = getCachedImages(output);
  if (known !== undefined) return known;
  const parsed = parseJSONValue(output);
  let images: string[];
  if (parsed === undefined || losesNumbers(output)) {
    images = [];
  } else {
    const allowed = imageStrip(parsed);
    images = allowed.size === 0 ? [] : fromJSON(parsed, output, 0, identity, allowed).images;
  }
  setCachedImages(output, images);
  return images;
}
