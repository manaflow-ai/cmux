import type { ModelFamily } from "../../../../../packages/protocol/src/ext/model-route.ts";

export type Usage = { model: string | null; input: number; output: number; cacheRead: number; cacheWrite: number };

type Json = Record<string, unknown>;
const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
const obj = (v: unknown): Json | null => (v && typeof v === "object" ? (v as Json) : null);

const MAX_PENDING = 16 * 1024 * 1024; // give up counting past this; the bytes still pass through

/**
 * Reads token counts out of a model response as its bytes go by. It never holds the stream
 * back: the proxy hands each chunk to the client first and to `push` second. For SSE it
 * parses only the `data:` lines that mention usage; for a JSON body it parses once at the end.
 */
export class UsageMeter {
  readonly usage: Usage = { model: null, input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
  private dec = new TextDecoder();
  private tail = "";
  private parts: Uint8Array[] = [];
  private bytes = 0;

  constructor(
    private readonly family: ModelFamily,
    private readonly sse: boolean,
  ) {}

  push(chunk: Uint8Array) {
    if (this.bytes > MAX_PENDING) return;
    if (!this.sse) {
      this.parts.push(chunk);
      this.bytes += chunk.byteLength;
      return;
    }
    const text = this.tail + this.dec.decode(chunk, { stream: true });
    let start = 0;
    for (let nl = text.indexOf("\n", start); nl >= 0; nl = text.indexOf("\n", start)) {
      this.line(text, start, nl);
      start = nl + 1;
    }
    this.tail = start ? text.slice(start) : text;
    this.bytes = this.tail.length;
  }

  /** Call once when the body ends (also on a cut stream: what was counted so far stands). */
  end() {
    if (this.sse) {
      if (this.tail) this.line(this.tail, 0, this.tail.length);
    } else if (this.parts.length && this.bytes <= MAX_PENDING) {
      try {
        this.event(JSON.parse(Buffer.concat(this.parts).toString("utf8")) as Json);
      } catch {}
    }
    this.tail = "";
    this.parts = [];
    return this.usage;
  }

  private line(text: string, start: number, end: number) {
    if (!text.startsWith("data:", start)) return;
    const at = text.indexOf('"usage"', start);
    if (at < 0 || at >= end) return;
    try {
      this.event(JSON.parse(text.slice(start + 5, end)) as Json);
    } catch {}
  }

  private event(e: Json) {
    // Messages API: message_start carries input and cache counts, message_delta the running output count.
    const message = obj(e.message);
    if (message) {
      if (typeof message.model === "string") this.usage.model = message.model;
      this.apply(obj(message.usage));
      return;
    }
    // Responses API: the final response.completed (or .incomplete/.failed) event wraps the response.
    const response = obj(e.response);
    if (response) {
      if (typeof response.model === "string") this.usage.model = response.model;
      this.apply(obj(response.usage));
      return;
    }
    // A whole JSON body, a message_delta, or a Chat Completions chunk.
    if (typeof e.model === "string") this.usage.model = e.model;
    this.apply(obj(e.usage));
  }

  private apply(u: Json | null) {
    if (!u) return;
    const out = this.usage;
    if (this.family === "anthropic") {
      // input_tokens excludes cached tokens here. Later events repeat or extend earlier counts.
      if (u.input_tokens !== undefined) out.input = num(u.input_tokens);
      if (u.output_tokens !== undefined) out.output = num(u.output_tokens);
      if (u.cache_read_input_tokens !== undefined) out.cacheRead = num(u.cache_read_input_tokens);
      if (u.cache_creation_input_tokens !== undefined) out.cacheWrite = num(u.cache_creation_input_tokens);
      return;
    }
    // Responses names them input/output, Chat Completions prompt/completion; both count cached tokens inside the input.
    const chat = u.prompt_tokens !== undefined || u.completion_tokens !== undefined;
    const input = num(chat ? u.prompt_tokens : u.input_tokens);
    const details = obj(chat ? u.prompt_tokens_details : u.input_tokens_details);
    const cached = Math.min(num(details?.cached_tokens), input);
    out.input = input - cached;
    out.cacheRead = cached;
    out.output = num(chat ? u.completion_tokens : u.output_tokens);
  }
}
