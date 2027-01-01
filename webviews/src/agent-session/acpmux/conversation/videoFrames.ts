// A look at a video's frames, as the transcript draws it (VideoFramesCard.tsx): the frames with the
// time of each, the video's name and length, instead of a tool row's raw output (Leo, 2026-11-01,
// after an agent's look at an attached video drew as a Shell card holding a long ffmpeg command with
// the Chat Uploads path printed twice, then a Read of a contact sheet: "i feel like cmux-next should
// give u better tools to deal with this kind of thing"). The source is the cmux agent tool
// `video_frames`: one image block per frame, plus a text block naming the video, its length and
// size and the time of each frame. The text is read loosely (a `key: value` note, a numbered list of
// frames, or the same facts as JSON), so a wording change in the tool never drops the card; a call
// whose frames cannot be found draws as any other tool row. Parsed once per tool snapshot
// (a WeakMap on the immutable call), never per render or per streamed token.
import type { AcpmuxActivity } from "../model";
import { mcpCall } from "./mcpCalls";
import { parseJSONValue } from "./toolResult";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type VideoFrame = {
  /// The frame as a `data:` URL (an ACP or MCP image block).
  src: string;
  /// Its time in the video, when the tool said it.
  atMs?: number;
};

export type VideoFrames = {
  /// The video's file, when the call or its note named one.
  path?: string;
  /// What the card calls the video: its file name, else "video".
  name?: string;
  durationMs?: number;
  width?: number;
  height?: number;
  frames: VideoFrame[];
  /// How many frames the call returned (the card draws at most `MAX_VIDEO_FRAMES`).
  count: number;
  /// The note's text without the frames, for the opened row.
  text: string;
};

/// The most frames a card draws; a call with more keeps the first ones.
export const MAX_VIDEO_FRAMES = 32;
/// The largest frame drawn (its base64 text), as for any tool image (direct.ts).
const MAX_FRAME_CHARS = 8 * 1024 * 1024;
const VIDEO_PATH = /(?:^|[\s"'`(=:])(\/[^\s"'`()<>[\]]+\.(?:mov|mp4|m4v|webm|mkv|avi))(?![\w-])/i;
const VIDEO_NAME = /\S*\.(?:mov|mp4|m4v|webm|mkv|avi)\b/gi;
const KEYED_PATH = /^(?:video|file|path|source)\s*:\s*((?:\/|file:\/\/).+\.(?:mov|mp4|m4v|webm|mkv|avi))\s*$/i;
/// The cmux tool's first line: `<path>: 16.40 s, 1920x1080, 30 fps, no audio. 8 frames below, …`
/// (cmux-tui `video_tools.rs` `describe`); the path is the file the tool read, spaces and all.
const HEADER = /^(.+?\.(?:mov|mp4|m4v|webm|mkv|avi)):\s+(\d+(?:\.\d+)?)\s*s,\s*(\d{1,5})\s*[x×]\s*(\d{1,5})\b/i;
const TOOL_NAME = /(?:^|[._\s:/-])video[_-]?frames$/i;
const IMAGE_MIME_RE = /^image\/(png|jpeg|gif|webp)$/;
const CLOCK_TIME_RE = /^(\d+):(\d{1,2})(?::(\d{1,2}))?(?:\.(\d+))?$/;
const UNIT_TIME_RE = /^(\d+(?:\.\d+)?)\s*(ms|s|sec|secs|seconds?)?$/;
const JSON_SIZE_RE = /(\d{2,5})\s*[x×]\s*(\d{2,5})/;
const ARG_PATH_KEYS = ["path", "file", "file_path", "video", "src", "source"] as const;
const JSON_PATH_KEYS = ["path", "file", "video", "source"] as const;
const DURATION_MS_KEYS = ["durationMs", "duration_ms"] as const;
const DURATION_SEC_KEYS = ["duration", "durationSeconds", "length"] as const;
const WIDTH_KEYS = ["width"] as const;
const HEIGHT_KEYS = ["height"] as const;
const FRAME_MS_KEYS = ["atMs", "at_ms", "timeMs", "timestampMs"] as const;
const FRAME_SEC_KEYS = ["at", "time", "timestamp", "t"] as const;

/// Whether `tool` is a call of the `video_frames` tool (any MCP server's, by Claude Code's
/// `mcp__<server>__video_frames` or Codex's `{server, tool}`).
export function isVideoFramesCall(tool: Tool): boolean {
  const call = mcpCall(tool);
  return call !== undefined && TOOL_NAME.test(call.tool);
}

const cache = new WeakMap<Tool, VideoFrames | null>();

/// The video and frames a finished `video_frames` call returned, or undefined for any other call,
/// a running one, a failed one, or one with no frame.
export function videoFrames(tool: Tool): VideoFrames | undefined {
  const known = cache.get(tool);
  if (known !== undefined) return known ?? undefined;
  const parsed = parse(tool);
  cache.set(tool, parsed ?? null);
  return parsed;
}

function parse(tool: Tool): VideoFrames | undefined {
  if (tool.status !== "completed" || !isVideoFramesCall(tool)) return undefined;
  const { images, texts } = blocks(tool.output);
  // The call's own image blocks, else its envelope's: never both, and never deduped, so a still
  // screen's identical frames keep their places and their times.
  const all = tool.images?.length ? tool.images : images;
  const sources = all.slice(0, MAX_VIDEO_FRAMES);
  if (sources.length === 0) return undefined;
  const text = texts.join("\n\n").trim();
  const facts = readFacts(text);
  const args = mcpCall(tool)?.args;
  // The note names the file the tool read (resolved); the argument is what the agent asked for.
  const path = facts.header ? facts.path : (argPath(args) ?? facts.path);
  const frames = sources.map((src, index) => {
    const atMs = facts.times[index];
    return atMs === undefined ? { src } : { src, atMs };
  });
  const out: VideoFrames = { frames, count: all.length, text };
  if (path) {
    out.path = path;
    out.name = baseName(path);
  } else if (facts.name) {
    out.name = facts.name;
  }
  if (facts.durationMs !== undefined) out.durationMs = facts.durationMs;
  if (facts.width && facts.height) {
    out.width = facts.width;
    out.height = facts.height;
  }
  return out;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

/// The image and text blocks of an MCP or ACP result, unwrapped from `{content: [...]}`, a bare
/// list, ACP's `{type: "content", content}` and a JSON-RPC `result`; plain text is one text block.
function blocks(output: string | undefined): { images: string[]; texts: string[] } {
  const images: string[] = [];
  const texts: string[] = [];
  const value = parseJSONValue(output);
  const visit = (node: unknown, depth: number): boolean => {
    if (depth > 6) return false;
    if (Array.isArray(node)) {
      let any = false;
      for (const entry of node) any = visit(entry, depth + 1) || any;
      return any;
    }
    if (!isRecord(node)) return false;
    if (node.type === "content") return visit(node.content, depth + 1);
    if (node.type === "text" && typeof node.text === "string") {
      texts.push(node.text);
      return true;
    }
    if (node.type === "image" && typeof node.data === "string" && typeof node.mimeType === "string") {
      if (IMAGE_MIME_RE.test(node.mimeType) && node.data.length <= MAX_FRAME_CHARS)
        images.push(`data:${node.mimeType};base64,${node.data}`);
      return true;
    }
    if (Array.isArray(node.content)) return visit(node.content, depth + 1);
    if (isRecord(node.result) || Array.isArray(node.result)) return visit(node.result, depth + 1);
    return false;
  };
  if (value === undefined || !visit(value, 0)) {
    if (output?.trim()) texts.push(output);
  }
  return { images, texts };
}

function argPath(args: unknown): string | undefined {
  if (!isRecord(args)) return undefined;
  for (let i = 0; i < ARG_PATH_KEYS.length; i += 1) {
    const key = ARG_PATH_KEYS[i]!;
    const value = args[key];
    if (typeof value === "string" && value.trim()) return value.trim();
  }
  return undefined;
}

/// A file name from a path or a `file://` URL.
const FILE_SCHEME_RE = /^file:\/\//;
const TRAILING_SEP_RE = /[/\\]+$/;
// Lines are scanned with indexOf("\n") in readFacts to avoid allocating a split array.
const DURATION_WORD_RE = /\b(duration|length)\b/;
const SIZE_DIM_RE = /(?:^|[\s,(·])(\d{2,5})\s*[x×]\s*(\d{2,5})\b/;
const FRAME_LINE_RE =
  /^(?:[-*•]\s*)?(?:frame\s*#?\s*\d+\b|#\d+\b|\d+[.)](?!\d))\s*[:\-–—@]?\s*(?:at\s+|t\s*=\s*)?(.*)$/i;
const BULLET_LINE_RE = /^[-*•]\s+(?:at\s+|t\s*=\s*)?(.*)$/i;

export function baseName(path: string): string {
  const clean = path.replace(FILE_SCHEME_RE, "").replace(TRAILING_SEP_RE, "");
  const sep = Math.max(clean.lastIndexOf("/"), clean.lastIndexOf("\\"));
  const name = sep < 0 ? clean : clean.slice(sep + 1);
  if (!name.includes("%")) return name;
  try {
    return decodeURIComponent(name);
  } catch {
    return name;
  }
}

type Facts = {
  /// The note opened with the cmux tool's header line.
  header?: boolean;
  path?: string;
  name?: string;
  durationMs?: number;
  width?: number;
  height?: number;
  times: (number | undefined)[];
};

/// A time as a tool writes it: `1:02.5`, `00:01:02.500`, `62.5s`, `62500ms`, `62.5` (seconds).
export function parseTime(token: string): number | undefined {
  const text = token.trim().toLowerCase();
  const clock = CLOCK_TIME_RE.exec(text);
  if (clock) {
    const a = Number(clock[1]);
    const b = Number(clock[2]);
    const c = clock[3];
    const h = c === undefined ? 0 : a;
    const m = c === undefined ? a : b;
    const s = c === undefined ? b : Number(c);
    const ms = clock[4] ? Number(`0.${clock[4]}`) * 1000 : 0;
    return Math.round((h * 3600 + m * 60 + s) * 1000 + ms);
  }
  const unit = UNIT_TIME_RE.exec(text);
  if (!unit) return undefined;
  const value = Number(unit[1]);
  return Math.round(unit[2] === "ms" ? value : value * 1000);
}

const TIME = /(\d+:\d{1,2}(?::\d{1,2})?(?:\.\d+)?|\d+(?:\.\d+)?\s*(?:ms|s|sec|secs|seconds?)\b)/i;

function numberAt(record: Record<string, unknown>, keys: readonly string[]): number | undefined {
  for (const key of keys) {
    const value = record[key];
    if (typeof value === "number" && Number.isFinite(value) && value >= 0) return value;
    if (typeof value === "string") {
      const time = parseTime(value);
      if (time !== undefined) return time;
    }
  }
  return undefined;
}

/// A time field of a JSON note: `atMs` / `durationMs` in ms, `at` / `time` / `duration` in seconds
/// when a number, as written when a string.
function jsonTime(
  record: Record<string, unknown>,
  msKeys: readonly string[],
  secondKeys: readonly string[],
): number | undefined {
  const ms = numberAt(record, msKeys);
  if (ms !== undefined) return Math.round(ms);
  for (const key of secondKeys) {
    const value = record[key];
    if (typeof value === "number" && Number.isFinite(value) && value >= 0) return Math.round(value * 1000);
    if (typeof value === "string") {
      const time = parseTime(value);
      if (time !== undefined) return time;
    }
  }
  return undefined;
}

function readFacts(text: string): Facts {
  const json = parseJSONValue(text);
  if (isRecord(json)) return jsonFacts(json);
  const facts: Facts = { times: [] };
  const header = HEADER.exec(text.trimStart());
  if (header) {
    facts.header = true;
    facts.path = header[1]!.trim();
    facts.durationMs = Math.round(Number(header[2]) * 1000);
    facts.width = Number(header[3]);
    facts.height = Number(header[4]);
  }
  let pos = 0;
  const len = text.length;
  while (pos <= len) {
    const nl = text.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl > pos && text.charCodeAt(nl - 1) === 13 ? nl - 1 : nl;
    const raw = text.slice(pos, lineEnd);
    pos = nl < 0 ? len + 1 : nl + 1;
    const line = raw.trim();
    if (!line) continue;
    const lower = line.toLowerCase();
    // "Video: /path/with spaces/clip.mp4" names the whole line's path, spaces and all (Chat Uploads).
    const named = facts.path ? undefined : KEYED_PATH.exec(line);
    if (named) facts.path = named[1]!.trim();
    const durationMatch = DURATION_WORD_RE.exec(lower);
    if (facts.durationMs === undefined && durationMatch) {
      const after = line.slice(durationMatch.index);
      const time = TIME.exec(after);
      if (time) facts.durationMs = parseTime(time[1]!);
    }
    if (facts.width === undefined) {
      // Not in a path or a file name (`clip_1280x720.mp4`).
      const size = SIZE_DIM_RE.exec(line.replace(VIDEO_NAME, " "));
      if (size) {
        facts.width = Number(size[1]);
        facts.height = Number(size[2]);
      }
    }
    // A frame's line: "frame 3 at 0:04.0", "#3 0:04.0", "3. 0:04.0", "- 0:04.0".
    const frame = FRAME_LINE_RE.exec(line);
    const bullet = !frame && BULLET_LINE_RE.exec(line);
    const rest = frame?.[1] ?? (bullet ? bullet[1] : undefined);
    if (rest !== undefined && !durationMatch) {
      const time = TIME.exec(rest);
      if (time) facts.times.push(parseTime(time[1]!));
    }
  }
  if (!facts.path) {
    const path = VIDEO_PATH.exec(text);
    if (path) facts.path = path[1];
  }
  return facts;
}

function jsonFacts(json: Record<string, unknown>): Facts {
  const facts: Facts = { times: [] };
  for (let i = 0; i < JSON_PATH_KEYS.length; i += 1) {
    const key = JSON_PATH_KEYS[i]!;
    if (typeof json[key] === "string") {
      facts.path = json[key] as string;
      break;
    }
  }
  if (!facts.path && typeof json.name === "string") facts.name = json.name;
  const duration = jsonTime(json, DURATION_MS_KEYS, DURATION_SEC_KEYS);
  if (duration !== undefined) facts.durationMs = duration;
  const width = numberAt(json, WIDTH_KEYS);
  const height = numberAt(json, HEIGHT_KEYS);
  if (width && height) {
    facts.width = Math.round(width);
    facts.height = Math.round(height);
  } else if (typeof json.size === "string") {
    const size = JSON_SIZE_RE.exec(json.size);
    if (size) {
      facts.width = Number(size[1]);
      facts.height = Number(size[2]);
    }
  }
  const frames = Array.isArray(json.frames) ? json.frames : Array.isArray(json.timestamps) ? json.timestamps : [];
  for (const frame of frames) {
    if (typeof frame === "number") facts.times.push(Math.round(frame * 1000));
    else if (typeof frame === "string") facts.times.push(parseTime(frame));
    else if (isRecord(frame)) facts.times.push(jsonTime(frame, FRAME_MS_KEYS, FRAME_SEC_KEYS));
    else facts.times.push(undefined);
  }
  return facts;
}

/// A frame's time as its badge says it: `m:ss`, `h:mm:ss`, with tenths under a minute's video
/// when two frames would otherwise read the same.
export function frameLabel(ms: number, tenths: boolean): string {
  const total = Math.max(0, ms) / 1000;
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const seconds = tenths
    ? (Math.floor(s * 10) / 10).toFixed(1).padStart(4, "0")
    : String(Math.floor(s)).padStart(2, "0");
  return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${seconds}` : `${m}:${seconds}`;
}

/// Whether whole seconds would show two of `frames` with the same time.
export function needsTenths(frames: readonly VideoFrame[]): boolean {
  const seen = new Set<number>();
  for (const frame of frames) {
    if (frame.atMs === undefined) continue;
    const second = Math.floor(frame.atMs / 1000);
    if (seen.has(second)) return true;
    seen.add(second);
  }
  return false;
}
