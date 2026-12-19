// l10n-allow-file: benchmark fixtures, not shipped UI.
// The shared Metal-transcript fixtures (Packages/Shared/CmuxMetalTranscript/Fixtures/transcript_fixtures.py) as the
// acpmux records the agent pane reads: the "before" half of the old-vs-Metal transcript comparison feeds the
// production pane the same items the Metal view draws.
//
// Mapping (one fixture item, one transcript entry):
//   user text        `user_message` (mux) + `turn_started`; the previous turn gets its `turn_result` first.
//   assistant text   `agent_message_chunk` records of at most CHUNK_BYTES each (acpmux stores a reply as the chunks
//                    that streamed; a single 100 MB record would pass paging.rs MAX_RECORD_BYTES and go as a stub).
//   thought          `agent_thought_chunk`.
//   tool             one `tool_call` (kind execute, the item's status) whose content is the item's text as output.
//   diff             one `tool_call` (kind edit) whose content is an ACP diff: the unified diff's old and new sides
//                    rebuilt from its hunks (context and `-` lines, context and `+` lines), as an agent ships it.
//   image            one `tool_call` (kind read) of a w x h PNG (ACP image block), as a Read of a screenshot.
// A trailing assistant item gets its `turn_result` (completed), so the chat opens finished.
//
//   bun bench/metal-baseline/fixtureRecords.ts mixed-1k [--size N] > mixed-1k.records.jsonl
import { deflateSync } from "node:zlib";
import path from "node:path";

export const SESSION = "0190a000-0000-7000-8000-00000000fc01";
export const CHUNK_BYTES = Number(process.env.METAL_BASELINE_CHUNK_BYTES ?? 64 * 1024);
const START = Date.UTC(2026, 11, 1, 9, 0, 0);

export type Item = {
  id: string;
  role: "user" | "assistant";
  kind: "text" | "thought" | "tool" | "diff" | "image";
  title?: string;
  status?: "completed" | "failed";
  text: string;
  w?: number;
  h?: number;
};
export type Rec = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };

const GENERATOR = path.resolve(
  import.meta.dir,
  "../../../Packages/Shared/CmuxMetalTranscript/Fixtures/transcript_fixtures.py",
);

/// The fixture set's items, from the shared generator (the same bytes the Swift port and the Metal bench read).
export async function loadItems(set: string, size?: number, seed = 1): Promise<Item[]> {
  const argv = ["python3", "-I", GENERATOR, set, "--seed", String(seed)];
  if (size) argv.push("--size", String(size));
  const child = Bun.spawn(argv, { stdout: "pipe", stderr: "inherit" });
  const text = await new Response(child.stdout).text();
  if ((await child.exited) !== 0) throw new Error(`fixture generator failed for ${set}`);
  return text
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as Item);
}

/// Splits `text` into pieces of at most `bytes` UTF-16 units, never inside a surrogate pair (pure).
export function chunks(text: string, bytes = CHUNK_BYTES): string[] {
  if (text.length <= bytes) return [text];
  const out: string[] = [];
  for (let at = 0; at < text.length; ) {
    let end = Math.min(text.length, at + bytes);
    const code = text.charCodeAt(end - 1);
    if (end < text.length && code >= 0xd800 && code <= 0xdbff) end -= 1;
    out.push(text.slice(at, end));
    at = end;
  }
  return out;
}

/// The old and new file text of a unified diff (pure): context lines on both sides, `-` old only, `+` new only.
export function diffSides(unified: string): { path: string; oldText: string; newText: string } {
  const lines = unified.split("\n");
  const old: string[] = [];
  const now: string[] = [];
  let file = "src/file.rs";
  for (const line of lines) {
    if (line.startsWith("+++ ")) {
      file = line.slice(4).replace(/^b\//, "");
      continue;
    }
    if (line.startsWith("--- ") || line.startsWith("@@")) continue;
    const mark = line[0];
    const body = line.slice(1);
    if (mark === "-") old.push(body);
    else if (mark === "+") now.push(body);
    else {
      old.push(body);
      now.push(body);
    }
  }
  return { path: `/home/dev/cmux/${file}`, oldText: `${old.join("\n")}\n`, newText: `${now.join("\n")}\n` };
}

// ---------- PNG (an image item's w x h picture) ----------
const CRC = Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
const crc32 = (bytes: Uint8Array) => {
  let c = 0xffffffff;
  for (const byte of bytes) c = CRC[(c ^ byte) & 0xff]! ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
};
const pngChunk = (type: string, data: Uint8Array) => {
  const out = new Uint8Array(12 + data.length);
  const view = new DataView(out.buffer);
  view.setUint32(0, data.length);
  out.set(new TextEncoder().encode(type), 4);
  out.set(data, 8);
  view.setUint32(8 + data.length, crc32(out.subarray(4, 8 + data.length)));
  return out;
};
const pngCache = new Map<string, string>();
/// A w x h RGB PNG as base64: a window-like screenshot (title bar, sidebar, bars), cached per size.
export function pngBase64(w: number, h: number): string {
  const key = `${w}x${h}`;
  const hit = pngCache.get(key);
  if (hit) return hit;
  const header = new Uint8Array(13);
  const view = new DataView(header.buffer);
  view.setUint32(0, w);
  view.setUint32(4, h);
  header.set([8, 2, 0, 0, 0], 8);
  const raw = new Uint8Array(h * (1 + w * 3));
  for (let y = 0; y < h; y++) {
    const row = y * (1 + w * 3);
    for (let x = 0; x < w; x++) {
      const at = row + 1 + x * 3;
      let rgb: [number, number, number] = [250, 250, 252];
      if (y < 28) rgb = [228, 229, 234];
      else if (x < w * 0.22) rgb = [238, 240, 245];
      else if ((y - 40) % 36 < 14 && x > w * 0.26 && x < w * (0.5 + ((y * 7) % 40) / 100)) rgb = [70, 110, 200];
      raw.set(rgb, at);
    }
  }
  const png = Buffer.concat([
    new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    pngChunk("IHDR", header),
    pngChunk("IDAT", new Uint8Array(deflateSync(raw))),
    pngChunk("IEND", new Uint8Array()),
  ]).toString("base64");
  pngCache.set(key, png);
  return png;
}

const update = (sessionId: string, value: Record<string, unknown>) => ({
  method: "session/update",
  params: { sessionId, update: value },
});

/// The acpmux records of `items` (one finished turn per user item) and the chat's summary.
export function toRecords(items: readonly Item[], sessionId = SESSION) {
  const events: Rec[] = [];
  let clock = START;
  let open = false;
  let turns = 0;
  const push = (dir: string, kind: string, msg: Record<string, unknown>) =>
    events.push({ sessionId, seq: events.length + 1, at: clock, dir, kind, msg });
  const end = () => {
    if (!open) return;
    push("mux", "turn_result", { status: "completed" });
    open = false;
  };
  const begin = (text: string) => {
    end();
    turns += 1;
    push("mux", "user_message", { text });
    push("mux", "turn_started", {});
    open = true;
  };
  let call = 0;
  for (const item of items) {
    clock += 1000;
    if (item.role === "user") {
      begin(item.text);
      continue;
    }
    if (!open) begin("Continue.");
    switch (item.kind) {
      case "text":
        for (const piece of chunks(item.text))
          push(
            "in",
            "agent_message_chunk",
            update(sessionId, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: piece } }),
          );
        break;
      case "thought":
        for (const piece of chunks(item.text))
          push(
            "in",
            "agent_thought_chunk",
            update(sessionId, { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: piece } }),
          );
        break;
      case "tool": {
        const command = (item.title ?? "Run").replace(/^Run `|`$/g, "");
        push(
          "in",
          "tool_call",
          update(sessionId, {
            sessionUpdate: "tool_call",
            toolCallId: `call-${++call}`,
            title: item.title ?? command,
            kind: "execute",
            status: item.status ?? "completed",
            rawInput: { command },
            content: [{ type: "content", content: { type: "text", text: item.text } }],
          }),
        );
        break;
      }
      case "diff": {
        const sides = diffSides(item.text);
        push(
          "in",
          "tool_call",
          update(sessionId, {
            sessionUpdate: "tool_call",
            toolCallId: `call-${++call}`,
            title: item.title ?? "Edit",
            kind: "edit",
            status: item.status ?? "completed",
            locations: [{ path: sides.path }],
            rawInput: { file_path: sides.path },
            content: [{ type: "diff", ...sides }],
          }),
        );
        break;
      }
      case "image": {
        const file = `/home/dev/cmux/${item.text}`;
        push(
          "in",
          "tool_call",
          update(sessionId, {
            sessionUpdate: "tool_call",
            toolCallId: `call-${++call}`,
            title: `Read ${item.text}`,
            kind: "read",
            status: "completed",
            locations: [{ path: file }],
            content: [
              {
                type: "content",
                content: { type: "image", mimeType: "image/png", data: pngBase64(item.w ?? 640, item.h ?? 360) },
              },
            ],
          }),
        );
        break;
      }
    }
  }
  end();
  const session = {
    sessionId,
    cwd: "/home/dev/cmux",
    title: "Transcript baseline",
    harness: "claude",
    family: "claude",
    status: "ready",
    turnCount: turns,
    updatedAt: clock,
    lastSeq: events.length,
  };
  return { events, session, turns };
}

if (import.meta.main) {
  const set = process.argv[2];
  if (!set) {
    console.error("usage: bun bench/metal-baseline/fixtureRecords.ts SET [--size N]");
    process.exit(2);
  }
  const sizeAt = process.argv.indexOf("--size");
  const items = await loadItems(set, sizeAt > 0 ? Number(process.argv[sizeAt + 1]) : undefined);
  const { events } = toRecords(items);
  for (const event of events) process.stdout.write(`${JSON.stringify(event)}\n`);
}
