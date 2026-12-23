// l10n-allow-file: generated chat text for the Metal transcript's differential check, not shipped UI.
// Seeded adversarial chats for the Metal transcript's differential check (sim/metal/README.md). A chat is a
// list of turns, each an opener, steps and an end; `records` writes the records acpmux would write for it, so
// the same chat drives React's reducer and the Metal feed. Shrinking edits the chat, never its records, so
// every shrunk chat is still one acpmux could write.
import { deflateSync } from "node:zlib";
import type { EventRecord } from "../../eventRecord";
import { SIM_SESSION, SIM_START } from "../script";

export type Family = "claude" | "codex";

export type Opener =
  | { k: "prompt"; text: string; images?: { w: number; h: number }[] }
  | { k: "incoming"; kind: "agent_message" | "notice"; text: string; from: string };

export type Step =
  | { k: "think"; text: string; cuts: number[] }
  /** A reply's text, cut at `cuts` (UTF-16 offsets on code point boundaries). `message` names the reply, as acpmux stamps it. */
  | { k: "say"; text: string; cuts: number[]; message: number }
  | {
      k: "tool";
      tool: "execute" | "read" | "edit";
      /** execute: the command; read: the path; edit: the path. */
      input: string;
      output: string;
      failed?: boolean;
      /** Shell output streamed before the result (`_meta.terminal_output_delta`), as Codex sends it. */
      deltas?: string[];
      /** A read that returned a picture of this size. */
      picture?: { w: number; h: number };
      /** Calls started together: this one's result comes after the next call's start. */
      parallel?: boolean;
    }
  /** The person's message into the running turn (`steer: true`), read by the agent `read` steps later or never. */
  | { k: "steer"; text: string; read: boolean }
  /** Another agent's message into the running turn. */
  | { k: "message"; text: string; from: string }
  /** A picture the agent sent in its reply (an image content chunk). */
  | { k: "picture"; w: number; h: number }
  /** The host's display changes here (chatDisplay.ts keys; `{}` is the default): the page tells the app the chat's new
   *  look mid-stream. It writes no record: the box check (boxes.ts) does it between records. */
  | { k: "look"; display: Record<string, string | number | boolean> }
  /** The app loses the page's list here, while what it asked the page for (code colours, equations, pictures) may still
   *  be on its way: the page's next post is answered with a resync. No record, as `look`. */
  | { k: "resync" };

/** What the box check does between records: after record `after`, the look changes or the app loses the list. */
export type PageAction = { after: number; look?: Record<string, string | number | boolean>; resync?: true };

export type End =
  | { k: "completed" }
  | { k: "failed"; error: string }
  /** The person's Stop: `stopping`, the running calls interrupted, a cancelled result. */
  | { k: "cancelled" }
  /** Still running (the chat's last turn only). */
  | { k: "open" };

export type Turn = { opener: Opener; steps: Step[]; end: End };
export type Chat = { name: string; family: Family; turns: Turn[] };

/** mulberry32: a small seeded generator, so a seed is a chat on any machine. */
export function random(seed: number) {
  let state = seed >>> 0;
  const next = () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
  const int = (lo: number, hi: number) => lo + Math.floor(next() * (hi - lo + 1));
  const pick = <T>(list: readonly T[]): T => list[Math.floor(next() * list.length)]!;
  const chance = (p: number) => next() < p;
  return { next, int, pick, chance };
}
type Random = ReturnType<typeof random>;

// Words with multi-byte characters: accents (one code point and combining), CJK, emoji with ZWJ and flags.
const WORDS = [
  "the",
  "layout",
  "renders",
  "a",
  "row",
  "under",
  "fold",
  "café",
  "naïve",
  "re\u0301sume\u0301",
  "日本語",
  "テスト",
  "👩‍💻",
  "🇺🇸",
  "🚀",
  "Grüße",
  "transcript",
  "streams",
  "chunk",
  "Ω",
  "build",
  "passes",
  "fails",
  "check",
  "über",
  "token",
  "width",
  "height",
  "cursor",
  "→",
  "≤",
  "emoji",
  "👍🏽",
  "segment",
  "message",
  "agent",
  "tool",
  "shell",
];

function words(rng: Random, count: number): string {
  const out: string[] = [];
  for (let index = 0; index < count; index += 1) {
    let word = rng.pick(WORDS);
    if (rng.chance(0.08)) word = `**${word}**`;
    else if (rng.chance(0.06)) word = `\`${word}\``;
    else if (rng.chance(0.03)) word = `[${word}](https://example.com/${index})`;
    out.push(word);
  }
  const text = out.join(" ");
  return text.charAt(0).toUpperCase() + text.slice(1) + ".";
}

function table(rng: Random): string {
  const columns = rng.int(2, 4);
  const head = Array.from({ length: columns }, (_, index) => `col ${index + 1}`);
  const rows = Array.from({ length: rng.int(1, 5) }, () =>
    Array.from({ length: columns }, () => words(rng, rng.int(1, 3)).replace(/\.$/, "")),
  );
  return [head, head.map(() => "---"), ...rows].map((row) => `| ${row.join(" | ")} |`).join("\n");
}

function fence(rng: Random, closed: boolean): string {
  const lines = Array.from({ length: rng.int(1, 14) }, (_, index) =>
    rng.chance(0.15)
      ? `let long${index} = "${"x".repeat(rng.int(80, 260))}";`
      : `let v${index} = ${index}; // ${rng.pick(WORDS)}`,
  );
  return `\`\`\`${rng.pick(["rust", "ts", "", "sh", "swift"])}\n${lines.join("\n")}${closed ? "\n```" : ""}`;
}

/** A reply: paragraphs, lists, headings, tables and fences; `openFence` leaves its last fence unclosed. */
function reply(rng: Random, openFence: boolean): string {
  const blocks: string[] = [];
  const count = rng.int(1, 5);
  for (let index = 0; index < count; index += 1) {
    const what = rng.int(0, 9);
    if (what <= 3) blocks.push(words(rng, rng.int(3, 40)));
    else if (what === 4)
      blocks.push(Array.from({ length: rng.int(2, 5) }, () => `- ${words(rng, rng.int(2, 9))}`).join("\n"));
    else if (what === 5) blocks.push(`## ${words(rng, rng.int(1, 4))}`);
    else if (what === 6) blocks.push(table(rng));
    else blocks.push(fence(rng, true));
  }
  if (openFence) blocks.push(fence(rng, false));
  return blocks.join("\n\n");
}

/** Cut points: on code point boundaries (never inside a surrogate pair, as acpmux's UTF-8 strings cannot be), often
 *  inside a grapheme (ZWJ, combining marks, flags) or a Markdown token (`**`, a fence's backticks, a table row). */
function cuts(rng: Random, text: string): number[] {
  const points: number[] = [];
  let offset = 0;
  for (const codePoint of text) {
    offset += codePoint.length;
    points.push(offset);
  }
  const count = Math.min(points.length - 1, rng.int(1, Math.max(1, Math.ceil(text.length / 18))));
  const set = new Set<number>();
  for (let index = 0; index < count; index += 1) set.add(rng.pick(points.slice(0, -1)));
  for (const token of ["**", "```", "|", "\u200d", "\u0301", "]("]) {
    const at = text.indexOf(token);
    if (at > 0 && rng.chance(0.5)) set.add(at + 1 < text.length && points.includes(at + 1) ? at + 1 : at);
  }
  return [...set].filter((at) => at > 0 && at < text.length).sort((a, b) => a - b);
}

const SHORT_COMMANDS = [
  "ls -la",
  "git status",
  "cargo test -p cmux-transcript",
  "rg -n retry src",
  "bun test test/a.test.ts",
  "cd webviews && bun run lint | tail -20",
  "ps -e | head",
];

function heredoc(rng: Random): string {
  const lines = Array.from({ length: rng.int(50, 320) }, (_, index) =>
    rng.chance(0.1)
      ? `  const row${index} = "${"y".repeat(rng.int(100, 300))}";`
      : `  step(${index}); // ${rng.pick(WORDS)}`,
  );
  return `cat > /tmp/probe.mjs <<'EOF'\n${lines.join("\n")}\nEOF\nnode /tmp/probe.mjs`;
}

function output(rng: Random): string {
  const what = rng.int(0, 5);
  if (what === 0) return "";
  if (what === 1) return "ok";
  if (what === 2)
    return [
      "  PID TTY           TIME CMD",
      ...Array.from(
        { length: rng.int(2, 20) },
        (_, index) =>
          `${String(100 + index).padStart(5)} ttys00${index % 9}    0:0${index % 9}.0${index % 7} /usr/bin/proc-${index}`,
      ),
    ].join("\n");
  if (what === 3) return "x".repeat(rng.int(300, 2000));
  return Array.from({ length: rng.int(3, 60) }, (_, index) => `line ${index}: ${words(rng, rng.int(1, 12))}`).join(
    "\n",
  );
}

function tool(rng: Random): Step {
  const kind = rng.pick(["execute", "execute", "execute", "read", "edit"] as const);
  if (kind === "read") {
    const picture = rng.chance(0.4) ? { w: rng.int(20, 900), h: rng.int(20, 700) } : undefined;
    return {
      k: "tool",
      tool: "read",
      input: picture ? "/tmp/shot.png" : "src/layout.rs",
      output: picture ? "" : output(rng),
      picture,
      failed: rng.chance(0.1),
    };
  }
  if (kind === "edit")
    return {
      k: "tool",
      tool: "edit",
      input: rng.pick(["src/layout.rs", "webviews/src/a.ts", "README.md"]),
      output: "",
    };
  const shape = rng.int(0, 5);
  const input =
    shape <= 2
      ? rng.pick(SHORT_COMMANDS)
      : shape === 3
        ? `node -e "${"console.log(process.argv.join(' ')); ".repeat(rng.int(8, 30))}"`
        : heredoc(rng);
  const text = output(rng);
  const deltas =
    rng.chance(0.4) && text
      ? text
          .split("\n")
          .reduce<string[]>(
            (parts, line, index) =>
              index % 3 === 0 ? [...parts, `${line}\n`] : [...parts.slice(0, -1), `${parts.at(-1)}${line}\n`],
            [],
          )
      : undefined;
  return {
    k: "tool",
    tool: "execute",
    input,
    output: text,
    failed: rng.chance(0.25),
    deltas,
    parallel: rng.chance(0.15),
  };
}

/** Chat `seed`: 1 to 6 turns of the shapes Aziz's chat broke on, plus the rest of what the pane draws. From seed
 *  `STRETCH` on, the shapes the page's rows took on later (``stretched``). */
export function generate(seed: number): Chat {
  if (seed >= STRETCH) return stretched(seed);
  const rng = random(seed * 7919 + 17);
  const family: Family = rng.chance(0.5) ? "codex" : "claude";
  const turns: Turn[] = [];
  const count = rng.int(1, 6);
  let message = 0;
  for (let index = 0; index < count; index += 1) {
    const opener: Opener = rng.chance(0.2)
      ? {
          k: "incoming",
          kind: rng.pick(["agent_message", "notice"] as const),
          text: words(rng, rng.int(3, 30)),
          from: rng.pick(["lane-2", "merge-bot", "reviewer"]),
        }
      : {
          k: "prompt",
          text: words(rng, rng.int(2, 60)),
          images: rng.chance(0.15) ? [{ w: rng.int(40, 1600), h: rng.int(40, 1200) }] : undefined,
        };
    const steps: Step[] = [];
    const work = rng.int(0, 7);
    for (let at = 0; at < work; at += 1) {
      const what = rng.int(0, 11);
      if (what <= 1) {
        const text = words(rng, rng.int(2, 20));
        steps.push({ k: "think", text, cuts: cuts(rng, text) });
      } else if (what <= 6) steps.push(tool(rng));
      else if (what <= 8) {
        message += 1;
        const text = reply(rng, false);
        steps.push({ k: "say", text, cuts: cuts(rng, text), message });
      } else if (what === 9) steps.push({ k: "message", text: words(rng, rng.int(2, 25)), from: "lane-3" });
      else if (what === 10) steps.push({ k: "picture", w: rng.int(30, 800), h: rng.int(30, 800) });
      else {
        // An interrupted reply: the person writes into it, the reply goes on under the same message.
        message += 1;
        const before = words(rng, rng.int(5, 40));
        steps.push({ k: "say", text: before, cuts: cuts(rng, before), message });
        steps.push({ k: "steer", text: words(rng, rng.int(2, 12)), read: rng.chance(0.8) });
        const after = reply(rng, false);
        steps.push({
          k: "say",
          text: after,
          cuts: cuts(rng, after),
          message: rng.chance(0.6) ? message : (message += 1),
        });
      }
    }
    // Most turns end on a reply, a few with a fence opened and never closed.
    if (rng.chance(0.85)) {
      message += 1;
      const text = reply(rng, rng.chance(0.15));
      steps.push({ k: "say", text, cuts: cuts(rng, text), message });
    }
    const last = index === count - 1;
    const roll = rng.next();
    const end: End =
      last && roll < 0.2
        ? { k: "open" }
        : roll < 0.65
          ? { k: "completed" }
          : roll < 0.82
            ? { k: "cancelled" }
            : {
                k: "failed",
                error: rng.pick([
                  "The model is overloaded.",
                  "Request timed out after 600 s.",
                  "invalid_api_key: the key was refused",
                ]),
              };
    turns.push({ opener, steps, end });
  }
  return { name: `seed-${seed}`, family, turns };
}

/** The first seed of the stretched chats. */
export const STRETCH = 1000;

/** TeX that KaTeX typesets, inline or on a line of its own. */
const TEX = [
  "a^2 + b^2 = c^2",
  "\\frac{1}{n}\\sum_{i=1}^{n} x_i",
  "\\sqrt{2} \\approx 1.414",
  "e^{i\\pi} + 1 = 0",
  "\\int_0^1 x^2\\,dx = \\tfrac{1}{3}",
  "\\binom{n}{k} = \\frac{n!}{k!(n-k)!}",
  "\\begin{pmatrix} 1 & 0 \\\\ 0 & 1 \\end{pmatrix}",
];
/** TeX it cannot: a command it has never heard of, a brace or an environment left open. The page answers the app's ask
 *  for these with no layout, and both draw the source. */
const BAD_TEX = ["\\gardenpath{x}", "\\frac{1}{", "x^{2", "\\begin{matrix} a & b"];

/** The looks a person may pick while a reply streams: wider, narrower, full width, another code font, a larger size (the
 *  page then draws the chat itself), and back to the default. */
const LOOKS: Record<string, string | number | boolean>[] = [
  { "agentPane.display.width": 960 },
  { "agentPane.display.width": 640 },
  { "agentPane.display.fullWidth": true },
  { "agentPane.display.code.family": "Fern Code" },
  { "agentPane.display.font.size": 16 },
  {},
];

/** A paragraph whose equation comes last, in its last chunks: its dollar alone, then half its TeX, then the rest. One in
 *  four cannot be typeset. */
function lateEquation(rng: Random): { text: string; cuts: number[] } {
  const tex = rng.chance(0.25) ? rng.pick(BAD_TEX) : rng.pick(TEX);
  const block = rng.chance(0.4);
  const lead = words(rng, rng.int(6, 40)).replace(/\.$/, "");
  const math = block ? `:\n\n$$${tex}$$` : ` when $${tex}$ holds.`;
  const text = lead + math;
  const open = lead.length + math.indexOf("$");
  const inner = open + (block ? 2 : 1);
  const late = [open, open + 1, inner + Math.floor(tex.length / 2), inner + tex.length];
  const all = new Set([...cuts(rng, lead), ...late]);
  return { text, cuts: [...all].filter((at) => at > 0 && at < text.length).sort((a, b) => a - b) };
}

/** A prompt with inline code and a table. */
function codeTablePrompt(rng: Random): string {
  const command = rng.pick([
    "make lint",
    "cargo fmt --check",
    "bun run gen",
    "rg -n TODO src",
    "swift build -c release",
  ]);
  const flag = rng.pick(["--quiet", "-j 8", "--offline", "--frozen"]);
  return `Compare \`${command}\` with and without \`${flag}\` and fill this in:\n\n${table(rng)}\n\nKeep \`${flag}\` in the last row.`;
}

/** A reply with code to colour and an equation to typeset: what the app asks the page for. */
const asking = (rng: Random) =>
  [words(rng, rng.int(4, 16)), fence(rng, true), `So $${rng.pick(TEX)}$ for every lot.`].join("\n\n");

/** Chat `seed` past ``STRETCH``: the shapes the page's own rows took on since the first seeds, among the first seeds' own:
 *  equations arriving late in a streamed paragraph, one the page cannot typeset, a prompt with inline code and a table, the
 *  look changing in the middle of a reply, and the app losing the page's list while its asks for code colours, pictures and
 *  equations are open. */
function stretched(seed: number): Chat {
  const rng = random(seed * 104729 + 3);
  const family: Family = rng.chance(0.5) ? "codex" : "claude";
  const turns: Turn[] = [];
  const count = rng.int(1, 4);
  let message = 0;
  let looked = false;
  for (let index = 0; index < count; index += 1) {
    const images = rng.chance(0.35) ? [{ w: rng.int(40, 1600), h: rng.int(40, 1200) }] : undefined;
    const text = rng.chance(0.4) ? codeTablePrompt(rng) : words(rng, rng.int(2, 40));
    const steps: Step[] = [];
    const say = (said: string, at = cuts(rng, said), same = false) => {
      if (!same) message += 1;
      steps.push({ k: "say", text: said, cuts: at, message });
    };
    for (let at = rng.int(1, 5); at > 0; at -= 1) {
      const what = rng.int(0, 9);
      if (what <= 2) {
        const late = lateEquation(rng);
        say(late.text, late.cuts);
      } else if (what <= 4) steps.push(tool(rng));
      else if (what === 5 && !looked) {
        // The look changes between two chunks of one reply, and the reply goes on.
        looked = true;
        say(words(rng, rng.int(5, 30)));
        steps.push({ k: "look", display: rng.pick(LOOKS) });
        say(` ${reply(rng, false)}`, undefined, true);
      } else if (what <= 7) {
        // Code and an equation the app asks the page for, then the list lost before the answers are in.
        say(asking(rng));
        steps.push({ k: "resync" });
        if (rng.chance(0.5)) say(reply(rng, false));
      } else say(reply(rng, rng.chance(0.15)));
    }
    if (rng.chance(0.7)) {
      const late = lateEquation(rng);
      say(late.text, late.cuts);
    }
    const roll = rng.next();
    const end: End =
      index === count - 1 && roll < 0.25 ? { k: "open" } : roll < 0.8 ? { k: "completed" } : { k: "cancelled" };
    turns.push({ opener: { k: "prompt", text, images }, steps, end });
  }
  return { name: `stretch-${seed}`, family, turns };
}

/** A PNG of `w` x `h` (one grey channel), so both sides read its size from its header. */
export function png(w: number, h: number): string {
  const crc = (bytes: Uint8Array) => {
    let c = ~0;
    for (const byte of bytes) {
      c ^= byte;
      for (let k = 0; k < 8; k += 1) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
    }
    return ~c >>> 0;
  };
  const chunk = (type: string, data: Uint8Array) => {
    const body = new Uint8Array(4 + data.length);
    body.set(Array.from(type).map((c) => c.charCodeAt(0)));
    body.set(data, 4);
    const out = new Uint8Array(12 + data.length);
    const view = new DataView(out.buffer);
    view.setUint32(0, data.length);
    out.set(body, 4);
    view.setUint32(8 + data.length, crc(body));
    return out;
  };
  const header = new Uint8Array(13);
  const view = new DataView(header.buffer);
  view.setUint32(0, w);
  view.setUint32(4, h);
  header.set([8, 0, 0, 0, 0], 8);
  const raw = new Uint8Array((w + 1) * h).fill(0x80);
  for (let row = 0; row < h; row += 1) raw[row * (w + 1)] = 0;
  const parts = [
    new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk("IHDR", header),
    chunk("IDAT", deflateSync(raw)),
    chunk("IEND", new Uint8Array()),
  ];
  return Buffer.concat(parts).toString("base64");
}

const split = (text: string, at: readonly number[]) => {
  const out: string[] = [];
  let from = 0;
  for (const offset of at) {
    if (offset <= from || offset >= text.length) continue;
    out.push(text.slice(from, offset));
    from = offset;
  }
  out.push(text.slice(from));
  return out;
};

/** The records acpmux writes for `chat`, on a virtual clock, with seq gaps where it writes records the pane skips. */
export const records = (chat: Chat): EventRecord[] => write(chat).records;

/** What the box check does between `chat`'s records (its `look` and `resync` steps), in order. */
export const pageActions = (chat: Chat): PageAction[] => write(chat).actions;

function write(chat: Chat): { records: EventRecord[]; actions: PageAction[] } {
  const out: EventRecord[] = [];
  const actions: PageAction[] = [];
  let seq = 0;
  let at = SIM_START;
  let calls = 0;
  const add = (dir: string, kind: string, msg: Record<string, unknown>, after = 200) => {
    seq += 1;
    at += after;
    out.push({ sessionId: SIM_SESSION, seq, at, dir, kind, msg });
  };
  const update = (sessionUpdate: string, fields: Record<string, unknown>, meta?: Record<string, unknown>) => ({
    jsonrpc: "2.0",
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate, ...fields }, ...(meta ? { _meta: meta } : {}) },
  });
  add("mux", "created", { harness: chat.family }, 0);
  chat.turns.forEach((turn, index) => {
    const turnId = `turn-${index + 1}`;
    const promptId = `prompt-${index + 1}`;
    if (turn.opener.k === "prompt") {
      const images = turn.opener.images?.map((image, n) => ({
        id: `img-${index}-${n}`,
        mimeType: "image/png",
        name: `shot-${n}.png`,
        width: image.w,
        height: image.h,
      }));
      add(
        "mux",
        "user_message",
        {
          text: turn.opener.text,
          promptId,
          turnId,
          client: "pane",
          _meta: { origin: { actor: "person" } },
          ...(images ? { images } : {}),
        },
        4_000,
      );
    } else {
      const provenance: Record<string, unknown> = {
        kind: turn.opener.kind,
        from: `sim-host/${turn.opener.from}`,
        fromName: turn.opener.from,
        fromSessionId: "sim-0000-0000-0000-0000000000aa",
        to: SIM_SESSION,
      };
      if (turn.opener.kind === "notice")
        Object.assign(provenance, {
          display: "line",
          notice: { sender: turn.opener.from, severity: "info", title: turn.opener.text.slice(0, 60) },
        });
      add(
        "mux",
        "user_message",
        { text: turn.opener.text, promptId, turnId, client: "acpmux-cli#1", _meta: { provenance } },
        4_000,
      );
    }
    add("mux", "status", { status: "running" }, 300);
    add("mux", "turn_started", { turnId, promptId }, 0);
    const open: string[] = [];
    let pending: { id: string; step: Extract<Step, { k: "tool" }> } | undefined;
    const finish = (id: string, step: Extract<Step, { k: "tool" }>) => {
      for (const data of step.deltas ?? [])
        add(
          "in",
          "tool_call_update",
          update("tool_call_update", {
            toolCallId: id,
            _meta: { terminal_output_delta: { data, terminal_id: `exec-${id}` } },
          }),
          120,
        );
      const content =
        step.tool === "edit"
          ? [
              {
                type: "diff",
                path: step.input,
                oldText: "fn a() {}\nlet x = 1;\n",
                newText: "fn a() {}\nlet x = 2;\nlet y = 3;\n",
              },
            ]
          : step.picture
            ? [
                {
                  type: "content",
                  content: { type: "image", data: png(step.picture.w, step.picture.h), mimeType: "image/png" },
                },
              ]
            : step.output
              ? [{ type: "content", content: { type: "text", text: step.output } }]
              : [];
      add(
        "in",
        "tool_call_update",
        update("tool_call_update", {
          toolCallId: id,
          status: step.failed ? "failed" : "completed",
          content,
          ...(step.tool === "execute"
            ? {
                rawOutput: {
                  exit_code: step.failed ? 1 : 0,
                  duration_ms: 40,
                  status: step.failed ? "failed" : "completed",
                },
              }
            : {}),
        }),
        600,
      );
      open.splice(open.indexOf(id), 1);
    };
    let segment = 0;
    let lastMessage = -1;
    for (const step of turn.steps) {
      if (step.k !== "tool" && pending) {
        finish(pending.id, pending.step);
        pending = undefined;
      }
      if (step.k === "think") {
        for (const part of split(step.text, step.cuts))
          add(
            "in",
            "agent_thought_chunk",
            update("agent_thought_chunk", { content: { type: "text", text: part } }),
            90,
          );
      } else if (step.k === "say") {
        if (step.message !== lastMessage) segment += 1;
        lastMessage = step.message;
        const messageId = `msg-${step.message}`;
        const meta = { acpmux: { segment: `${turnId}.${segment}` } };
        const phase = (value: string) => ({ _meta: { codex: { phase: value } } });
        // Codex stamps a message's phase in an empty chunk before its text and after it (message_phases.rs).
        if (chat.family === "codex")
          add(
            "in",
            "agent_message_chunk",
            update(
              "agent_message_chunk",
              { content: { type: "text", text: "" }, messageId, ...phase("commentary") },
              meta,
            ),
            60,
          );
        for (const part of split(step.text, step.cuts))
          add(
            "in",
            "agent_message_chunk",
            update("agent_message_chunk", { content: { type: "text", text: part }, messageId }, meta),
            70,
          );
        if (chat.family === "codex")
          add(
            "in",
            "agent_message_chunk",
            update(
              "agent_message_chunk",
              { content: { type: "text", text: "" }, messageId, ...phase("commentary") },
              meta,
            ),
            30,
          );
      } else if (step.k === "tool") {
        calls += 1;
        const id = `call-${calls}`;
        const title =
          step.tool === "execute" ? step.input : step.tool === "read" ? `Read ${step.input}` : `Edit ${step.input}`;
        add(
          "in",
          "tool_call",
          update("tool_call", {
            toolCallId: id,
            title,
            kind: step.tool,
            status: "in_progress",
            ...(step.tool === "execute"
              ? { rawInput: { command: step.input, cwd: "/work" } }
              : { rawInput: { file_path: step.input }, locations: [{ path: step.input }] }),
          }),
          300,
        );
        open.push(id);
        if (pending) {
          finish(pending.id, pending.step);
          pending = undefined;
        }
        if (step.parallel) pending = { id, step };
        else finish(id, step);
      } else if (step.k === "steer") {
        const steerId = `steer-${seq + 1}`;
        add(
          "mux",
          "user_message",
          {
            text: step.text,
            promptId: steerId,
            turnId,
            steer: true,
            client: "pane",
            _meta: { origin: { actor: "person" } },
          },
          300,
        );
        if (step.read) add("mux", "steer_read", { promptId: steerId, turnId }, 900);
      } else if (step.k === "message") {
        add(
          "mux",
          "user_message",
          {
            text: step.text,
            steer: true,
            turnId,
            promptId: `${promptId}-steer-${seq + 1}`,
            client: "acpmux-peer#sim",
            _meta: {
              provenance: {
                kind: "agent_message",
                from: "fromAgent",
                fromName: step.from,
                fromSessionId: "sim-0000-0000-0000-0000000000bb",
                to: SIM_SESSION,
              },
            },
          },
          400,
        );
      } else if (step.k === "picture") {
        add(
          "in",
          "agent_message_chunk",
          update("agent_message_chunk", {
            content: { type: "image", data: png(step.w, step.h), mimeType: "image/png" },
          }),
          200,
        );
      } else if (step.k === "look") actions.push({ after: seq, look: step.display });
      else if (step.k === "resync") actions.push({ after: seq, resync: true });
    }
    if (pending) finish(pending.id, pending.step);
    if (turn.end.k === "open") return;
    if (turn.end.k === "cancelled") add("mux", "stopping", { turnId }, 300);
    if (turn.end.k === "failed") add("mux", "turn_error", { turnId, error: turn.end.error }, 500);
    else add("mux", "turn_end", { turnId, stopReason: turn.end.k === "cancelled" ? "cancelled" : "end_turn" }, 500);
    const status = turn.end.k;
    add(
      "mux",
      "turn_result",
      {
        status,
        turnId,
        promptId,
        harness: chat.family,
        stopReason: status === "cancelled" ? "cancelled" : "end_turn",
        ...(turn.end.k === "failed" ? { error: turn.end.error, errorText: turn.end.error } : { outputTokens: 1200 }),
      },
      20,
    );
    add("mux", "status", { status: "ready" }, 10);
  });
  return { records: out, actions };
}

/** Smaller chats than `chat`, biggest cut first: whole turns, then steps, then shorter texts and fewer cuts. */
export function* shrinks(chat: Chat): Generator<Chat> {
  const withTurns = (turns: Turn[]): Chat => ({ ...chat, turns });
  for (let index = 0; index < chat.turns.length; index += 1)
    if (chat.turns.length > 1) yield withTurns(chat.turns.filter((_, at) => at !== index));
  for (let index = 0; index < chat.turns.length; index += 1) {
    const turn = chat.turns[index]!;
    const replace = (next: Turn) => withTurns(chat.turns.map((old, at) => (at === index ? next : old)));
    for (let at = 0; at < turn.steps.length; at += 1)
      yield replace({ ...turn, steps: turn.steps.filter((_, n) => n !== at) });
    if (turn.end.k !== "completed" && turn.end.k !== "open") yield replace({ ...turn, end: { k: "completed" } });
    // Halved by code point: a lone surrogate is no string acpmux could write (its JSON would not parse).
    const opening = Array.from(turn.opener.text);
    if (opening.length > 12)
      yield replace({
        ...turn,
        opener: { ...turn.opener, text: opening.slice(0, Math.ceil(opening.length / 2)).join("") } as Opener,
      });
    for (let at = 0; at < turn.steps.length; at += 1) {
      const step = turn.steps[at]!;
      const put = (next: Step) => replace({ ...turn, steps: turn.steps.map((old, n) => (n === at ? next : old)) });
      if ((step.k === "say" || step.k === "think") && step.text.length > 12) {
        const points = Array.from(step.text);
        const half = points.slice(0, Math.ceil(points.length / 2)).join("");
        yield put({ ...step, text: half, cuts: step.cuts.filter((cut) => cut < half.length) });
      }
      if ((step.k === "say" || step.k === "think") && step.cuts.length > 0)
        yield put({ ...step, cuts: step.cuts.filter((_, n) => n % 2 === 1) });
      if (step.k === "tool") {
        if (step.output.length > 8)
          yield put({ ...step, output: step.output.slice(0, Math.ceil(step.output.length / 2)) });
        if (step.deltas) yield put({ ...step, deltas: undefined });
        if (step.parallel) yield put({ ...step, parallel: undefined });
        const lines = step.input.split("\n");
        if (lines.length > 4)
          yield put({
            ...step,
            input: [...lines.slice(0, Math.ceil(lines.length / 2)), ...lines.slice(-2)].join("\n"),
          });
      }
    }
  }
}
