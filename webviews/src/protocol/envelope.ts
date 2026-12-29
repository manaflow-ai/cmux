// Wire envelope of the pane protocol (spec: "Wire"). Every text message is one JSON object
// with a `t` tag. Binary frames carry byte-stream data: [u32 stream id BE][u32 credit BE][payload].
//
// Additions beyond spec draft v0 (flagged for the IR/spec owners):
// - `open` carries `id` and optional `params`; the peer answers with the normal `ok`/`err`
//   for that id, so an unknown stream op fails like an unknown call.
// - `end` closes one direction of a byte stream; `code`/`message` mark an abort.
// - Stream ids are allocated by parity: the dialing side ("client") uses odd ids and the
//   accepting side ("server") even ids, so both peers can open streams without collisions.

export const MAX_MESSAGE_BYTES = 16 * 1024 * 1024;
export const MAX_U32 = 0xffff_ffff;
export const BINARY_HEADER_BYTES = 8;

/**
 * The 16 MiB limit is in UTF-8 wire bytes; one UTF-16 unit can be up to 3 bytes, so `length`
 * alone undercounts. Strings that cannot exceed the limit even at 3 bytes per unit skip the scan.
 */
export function exceedsMessageLimit(text: string): boolean {
  if (text.length * 3 <= MAX_MESSAGE_BYTES) return false;
  if (text.length > MAX_MESSAGE_BYTES) return true;
  return utf8ByteLength(text) > MAX_MESSAGE_BYTES;
}

/** Exact UTF-8 size of a JS string, without encoding it. */
export function utf8ByteLength(text: string): number {
  return exactUtf8Length(text);
}

function exactUtf8Length(text: string): number {
  const len = text.length;
  let bytes = 0;
  let i = 0;
  const end4 = len - 3;
  while (i < end4) {
    const c0 = text.charCodeAt(i);
    const c1 = text.charCodeAt(i + 1);
    const c2 = text.charCodeAt(i + 2);
    const c3 = text.charCodeAt(i + 3);
    if (((c0 | c1 | c2 | c3) & 0xff80) === 0) {
      bytes += 4;
      i += 4;
      continue;
    }
    if (c0 < 0x80) bytes += 1;
    else if (c0 < 0x800) bytes += 2;
    else if (c0 >= 0xd800 && c0 <= 0xdbff) {
      if (c1 >= 0xdc00 && c1 <= 0xdfff) {
        bytes += 4;
        i += 2;
        continue;
      }
      bytes += 3;
    } else bytes += 3; // BMP and lone surrogates (encoded as U+FFFD, 3 bytes).
    i += 1;
  }
  for (; i < len; i += 1) {
    const unit = text.charCodeAt(i);
    if (unit < 0x80) bytes += 1;
    else if (unit < 0x800) bytes += 2;
    else if (unit >= 0xd800 && unit <= 0xdbff && i + 1 < len) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else bytes += 3;
    } else bytes += 3; // BMP and lone surrogates (encoded as U+FFFD, 3 bytes).
  }
  return bytes;
}

export type JsonValue = null | boolean | number | string | JsonValue[] | { [key: string]: JsonValue };

export interface CallMessage {
  t: "call";
  id: number;
  op: string;
  params: unknown;
  cap?: string;
  /** Decision 31: a client-generated operation id; providers echo it on the events the call caused. */
  opid?: string;
}
export interface OkMessage {
  t: "ok";
  id: number;
  value: unknown;
}
export interface ErrMessage {
  t: "err";
  id: number;
  code: string;
  message: string;
  retryable: boolean;
  details?: Record<string, unknown>;
}
export interface SubMessage {
  t: "sub";
  id: number;
  stream: string;
  filter?: Record<string, unknown>;
  cap?: string;
}
export interface EvMessage {
  t: "ev";
  sub: number;
  seq: number;
  data: unknown;
  /** True on the first event after the provider dropped events from a full queue. */
  gap?: true;
  /** Decision 31: the opid of the call that caused this event. */
  opid?: string;
}
export interface UnsubMessage {
  t: "unsub";
  sub: number;
}
export interface CancelMessage {
  t: "cancel";
  id: number;
}
export interface ReleaseMessage {
  t: "release";
  handle: string;
}
export interface OpenMessage {
  t: "open";
  id: number;
  stream: number;
  op: string;
  params?: unknown;
  cap?: string;
}
export interface CreditMessage {
  t: "credit";
  stream: number;
  bytes: number;
}
export interface EndMessage {
  t: "end";
  stream: number;
  code?: string;
  message?: string;
}

export type Envelope =
  | CallMessage
  | OkMessage
  | ErrMessage
  | SubMessage
  | EvMessage
  | UnsubMessage
  | CancelMessage
  | ReleaseMessage
  | OpenMessage
  | CreditMessage
  | EndMessage;

export class EnvelopeError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "EnvelopeError";
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** Request, subscription and seq ids are 1..2^53-1 (decision 12): exact in JSON in every language. */
function isId(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 1;
}

/** `ok`/`err` may also carry id 0, which is reserved for the auth reply (decision 5). */
function isResultId(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

/** Stream ids are 1..2^32-1: they must also fit the u32 in a binary frame header. */
function isStreamId(value: unknown): value is number {
  return isU32(value) && value >= 1;
}

function isU32(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= MAX_U32;
}

const OPID_CHAR = new Uint8Array(128);
for (let c = 48; c <= 57; c += 1) OPID_CHAR[c] = 1;
for (let c = 65; c <= 90; c += 1) OPID_CHAR[c] = 1;
for (let c = 97; c <= 122; c += 1) OPID_CHAR[c] = 1;
OPID_CHAR[45] = 1;
OPID_CHAR[46] = 1;
OPID_CHAR[58] = 1;
OPID_CHAR[95] = 1;

/** Decision 31: an opid is 1 to 128 characters of [A-Za-z0-9._:-]. */
function isOpidValue(v: unknown): v is string {
  if (typeof v !== "string") return false;
  const len = v.length;
  if (len === 0 || len > 128) return false;
  for (let i = 0; i < len; i += 1) {
    const c = v.charCodeAt(i);
    if (c >= 128 || OPID_CHAR[c] === 0) return false;
  }
  return true;
}

const OPID_WHAT = "1 to 128 characters of [A-Za-z0-9._:-]";

function failField(t: string, key: string, what: string): never {
  throw new EnvelopeError(`${t}.${key} must be ${what}`);
}

/** Parses and shape-checks one text message. Throws EnvelopeError for anything malformed. */
export function decodeEnvelope(text: string): Envelope {
  if (exceedsMessageLimit(text)) throw new EnvelopeError("message exceeds 16 MiB");
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch {
    throw new EnvelopeError("message is not valid JSON");
  }
  return checkEnvelope(raw);
}

export function checkEnvelope(raw: unknown): Envelope {
  if (!isRecord(raw)) throw new EnvelopeError("message must be a JSON object");
  switch (raw.t) {
    case "call": {
      const id = raw.id;
      if (!isId(id)) failField("call", "id", "an id in 1..2^53-1");
      const op = raw.op;
      if (typeof op !== "string") failField("call", "op", "a string");
      const msg: CallMessage = {
        t: "call",
        id,
        op,
        params: raw.params === undefined ? {} : raw.params,
      };
      const cap = raw.cap;
      if (cap !== undefined) {
        if (typeof cap !== "string") failField("call", "cap", "a string");
        msg.cap = cap;
      }
      const opid = raw.opid;
      if (opid !== undefined) {
        if (!isOpidValue(opid)) failField("call", "opid", OPID_WHAT);
        msg.opid = opid;
      }
      return msg;
    }
    case "ok": {
      const id = raw.id;
      if (!isResultId(id)) failField("ok", "id", "an id in 0..2^53-1");
      return {
        t: "ok",
        id,
        value: raw.value === undefined ? null : raw.value,
      };
    }
    case "err": {
      const id = raw.id;
      if (!isResultId(id)) failField("err", "id", "an id in 0..2^53-1");
      const code = raw.code;
      if (typeof code !== "string") failField("err", "code", "a string");
      const message = raw.message;
      if (typeof message !== "string") failField("err", "message", "a string");
      const retryable = raw.retryable;
      if (typeof retryable !== "boolean") failField("err", "retryable", "a boolean");
      const msg: ErrMessage = {
        t: "err",
        id,
        code,
        message,
        retryable,
      };
      const details = raw.details;
      if (details !== undefined) {
        if (!isRecord(details)) failField("err", "details", "an object");
        msg.details = details;
      }
      return msg;
    }
    case "sub": {
      const id = raw.id;
      if (!isId(id)) failField("sub", "id", "an id in 1..2^53-1");
      const stream = raw.stream;
      if (typeof stream !== "string") failField("sub", "stream", "a string");
      const msg: SubMessage = {
        t: "sub",
        id,
        stream,
      };
      const filter = raw.filter;
      if (filter !== undefined) {
        if (!isRecord(filter)) failField("sub", "filter", "an object");
        msg.filter = filter;
      }
      const cap = raw.cap;
      if (cap !== undefined) {
        if (typeof cap !== "string") failField("sub", "cap", "a string");
        msg.cap = cap;
      }
      return msg;
    }
    case "ev": {
      const sub = raw.sub;
      if (!isId(sub)) failField("ev", "sub", "an id in 1..2^53-1");
      const seq = raw.seq;
      if (!isId(seq)) failField("ev", "seq", "an id in 1..2^53-1");
      const msg: EvMessage = {
        t: "ev",
        sub,
        seq,
        data: raw.data === undefined ? null : raw.data,
      };
      // Decision 15: the provider dropped events before this one. Omitted when false.
      const gap = raw.gap;
      if (gap !== undefined) {
        if (typeof gap !== "boolean") failField("ev", "gap", "a boolean");
        if (gap) msg.gap = true;
      }
      const opid = raw.opid;
      if (opid !== undefined) {
        if (!isOpidValue(opid)) failField("ev", "opid", OPID_WHAT);
        msg.opid = opid;
      }
      return msg;
    }
    case "unsub": {
      const sub = raw.sub;
      if (!isId(sub)) failField("unsub", "sub", "an id in 1..2^53-1");
      return { t: "unsub", sub };
    }
    case "cancel": {
      const id = raw.id;
      if (!isId(id)) failField("cancel", "id", "an id in 1..2^53-1");
      return { t: "cancel", id };
    }
    case "release": {
      const handle = raw.handle;
      if (typeof handle !== "string") failField("release", "handle", "a string");
      return { t: "release", handle };
    }
    case "open": {
      const id = raw.id;
      if (!isId(id)) failField("open", "id", "an id in 1..2^53-1");
      const stream = raw.stream;
      if (!isStreamId(stream)) failField("open", "stream", "a stream id in 1..2^32-1");
      const op = raw.op;
      if (typeof op !== "string") failField("open", "op", "a string");
      const msg: OpenMessage = {
        t: "open",
        id,
        stream,
        op,
      };
      if (raw.params !== undefined) msg.params = raw.params;
      const cap = raw.cap;
      if (cap !== undefined) {
        if (typeof cap !== "string") failField("open", "cap", "a string");
        msg.cap = cap;
      }
      return msg;
    }
    case "credit": {
      const stream = raw.stream;
      if (!isStreamId(stream)) failField("credit", "stream", "a stream id in 1..2^32-1");
      const bytes = raw.bytes;
      if (!isU32(bytes)) failField("credit", "bytes", "a u32");
      return { t: "credit", stream, bytes };
    }
    case "end": {
      const stream = raw.stream;
      if (!isStreamId(stream)) failField("end", "stream", "a stream id in 1..2^32-1");
      const msg: EndMessage = { t: "end", stream };
      const code = raw.code;
      if (code !== undefined) {
        if (typeof code !== "string") failField("end", "code", "a string");
        msg.code = code;
      }
      const message = raw.message;
      if (message !== undefined) {
        if (typeof message !== "string") failField("end", "message", "a string");
        msg.message = message;
      }
      return msg;
    }
    default:
      throw new EnvelopeError(`unknown message type ${JSON.stringify(raw.t)}`);
  }
}

export function encodeEnvelope(msg: Envelope): string {
  const text = JSON.stringify(msg);
  if (exceedsMessageLimit(text)) throw new EnvelopeError("message exceeds 16 MiB; use a byte stream");
  return text;
}

export interface BinaryFrame {
  stream: number;
  /** Credit granted to the receiver of this frame for the reverse direction; 0 means none. */
  credit: number;
  payload: Uint8Array;
}

export function encodeBinaryFrame(frame: BinaryFrame): Uint8Array {
  const stream = frame.stream;
  const credit = frame.credit;
  if (!isStreamId(stream) || !isU32(credit)) {
    throw new EnvelopeError("stream id must be in 1..2^32-1 and credit a u32");
  }
  const payload = frame.payload;
  if (payload.byteLength + BINARY_HEADER_BYTES > MAX_MESSAGE_BYTES) {
    throw new EnvelopeError("binary frame exceeds 16 MiB");
  }
  const out = new Uint8Array(BINARY_HEADER_BYTES + payload.byteLength);
  out[0] = (stream >>> 24) & 0xff;
  out[1] = (stream >>> 16) & 0xff;
  out[2] = (stream >>> 8) & 0xff;
  out[3] = stream & 0xff;
  out[4] = (credit >>> 24) & 0xff;
  out[5] = (credit >>> 16) & 0xff;
  out[6] = (credit >>> 8) & 0xff;
  out[7] = credit & 0xff;
  out.set(payload, BINARY_HEADER_BYTES);
  return out;
}

export function decodeBinaryFrame(bytes: Uint8Array): BinaryFrame {
  if (bytes.byteLength < BINARY_HEADER_BYTES) throw new EnvelopeError("binary frame shorter than its 8-byte header");
  if (bytes.byteLength > MAX_MESSAGE_BYTES) throw new EnvelopeError("binary frame exceeds 16 MiB");
  const stream = ((bytes[0]! << 24) | (bytes[1]! << 16) | (bytes[2]! << 8) | bytes[3]!) >>> 0;
  if (stream === 0) throw new EnvelopeError("binary frame for stream 0");
  return {
    stream,
    credit: ((bytes[4]! << 24) | (bytes[5]! << 16) | (bytes[6]! << 8) | bytes[7]!) >>> 0,
    payload: bytes.subarray(BINARY_HEADER_BYTES),
  };
}
