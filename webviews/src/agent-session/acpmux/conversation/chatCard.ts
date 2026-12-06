// Chat cards (docs/cmux-next/chat-cards.md): a ```cmux-card fence whose body is one JSON object. The schema is
// one for every client (schemas/chat-card/vectors.json; the Mac and iPhone read it in CmuxHomeCore's Cards/, the
// CLI writes it in cmux-tui cli/chat_send/card.rs). The Mac's Home transcript draws the cards; this pane shows each
// card's Markdown (its link, its picture table, its question and replies), so a reader never sees the JSON.

import { intl } from "../../../ui/intl";

export const CHAT_CARD_FENCE = "cmux-card";
const MAX_BODY_BYTES = 16 * 1024;
const REASONS = new Set(["money", "legal", "destructive", "credential", "setup"]);

export type ChatCard =
  | { card: "screen"; machine: string; address?: string; note?: string }
  | { card: "preview"; url: string; title?: string; note?: string }
  | { card: "compare"; title?: string; columns: string[]; rows: { label: string; shots: string[] }[] }
  | {
      card: "question";
      id: string;
      question: string;
      reason: string;
      options: { label: string; reply: string; destructive: boolean }[];
    };

/// A card, or the name of the field that refused the body (`json` when it is no JSON object or too long).
export type ChatCardResult = { ok: true; card: ChatCard } | { ok: false; refusal: string };

class Refused extends Error {
  constructor(readonly field: string) {
    super(field);
  }
}

/// Characters as a reader sees them (grapheme clusters), as Swift's `count` and the CLI count them.
function characters(text: string): number {
  let count = 0;
  for (const _ of intl.Segmenter(undefined, { granularity: "grapheme" }).segment(text)) count += 1;
  return count;
}

/// `raw` as one trimmed line of 1...max characters, else undefined.
function line(raw: unknown, max: number): string | undefined {
  if (typeof raw !== "string" || /[\n\r\v\f\u0085\u2028\u2029]/.test(raw)) return undefined;
  const text = raw.replace(/^[ \t]+|[ \t]+$/g, "");
  return text && characters(text) <= max ? text : undefined;
}

function field(object: Record<string, unknown>, name: string, max: number, required: true): string;
function field(object: Record<string, unknown>, name: string, max: number, required?: false): string | undefined;
function field(object: Record<string, unknown>, name: string, max: number, required = false): string | undefined {
  if (!(name in object)) {
    if (required) throw new Refused(name);
    return undefined;
  }
  const text = line(object[name], max);
  if (text === undefined) throw new Refused(name);
  return text;
}

const plain = (text: string, extra: string) =>
  Array.from(text).every((c) => /[A-Za-z0-9]/.test(c) || extra.includes(c));

function isSource(source: string): boolean {
  if (/[\s()]/.test(source)) return false;
  if (source.startsWith("/")) return true;
  const lower = source.toLowerCase();
  if (lower.startsWith("file:///")) return true;
  if (!lower.startsWith("https://")) return false;
  try {
    return new URL(source).hostname !== "";
  } catch {
    return false;
  }
}

function read(object: Record<string, unknown>): ChatCard {
  switch (object.card) {
    case "screen": {
      const machine = field(object, "machine", 63, true);
      if (!plain(machine, "._-")) throw new Refused("machine");
      const address = field(object, "address", 253);
      if (address !== undefined && !plain(address, ".-:")) throw new Refused("address");
      return { card: "screen", machine, address, note: field(object, "note", 140) };
    }
    case "preview": {
      const url = field(object, "url", 2048, true);
      let parsed: URL;
      try {
        parsed = new URL(url);
      } catch {
        throw new Refused("url");
      }
      if ((parsed.protocol !== "http:" && parsed.protocol !== "https:") || !parsed.hostname) throw new Refused("url");
      return { card: "preview", url, title: field(object, "title", 80), note: field(object, "note", 140) };
    }
    case "compare": {
      const title = field(object, "title", 80);
      const columns = object.columns;
      if (!Array.isArray(columns) || columns.length < 2 || columns.length > 4) throw new Refused("columns");
      const names = columns.map((c) => line(c, 40));
      if (names.some((n) => n === undefined)) throw new Refused("columns");
      const rows = object.rows;
      if (!Array.isArray(rows) || rows.length < 1 || rows.length > 6) throw new Refused("rows");
      return {
        card: "compare",
        title,
        columns: names as string[],
        rows: rows.map((row) => {
          if (typeof row !== "object" || row === null) throw new Refused("rows");
          const { label: rawLabel, shots } = row as Record<string, unknown>;
          const label = line(rawLabel, 40);
          if (label === undefined || !Array.isArray(shots) || shots.length !== names.length) throw new Refused("rows");
          if (!shots.every((s) => typeof s === "string" && isSource(s) && s.length <= 2048)) throw new Refused("shots");
          return { label, shots: shots as string[] };
        }),
      };
    }
    case "question": {
      const id = field(object, "id", 64, true);
      if (!plain(id, "._-")) throw new Refused("id");
      const question = field(object, "question", 300, true);
      if (typeof object.reason !== "string" || !REASONS.has(object.reason)) throw new Refused("reason");
      const options = object.options;
      if (!Array.isArray(options) || options.length < 2 || options.length > 4) throw new Refused("options");
      const read = options.map((raw) => {
        if (typeof raw !== "object" || raw === null) throw new Refused("options");
        const option = raw as Record<string, unknown>;
        const label = line(option.label, 40);
        if (label === undefined) throw new Refused("options");
        let reply = label;
        if ("reply" in option) {
          const text = line(option.reply, 200);
          if (text === undefined || text.includes("`")) throw new Refused("options");
          reply = text;
        } else if (label.includes("`")) throw new Refused("options");
        if (option.style !== undefined && option.style !== "destructive") throw new Refused("options");
        return { label, reply, destructive: option.style === "destructive" };
      });
      if (new Set(read.map((o) => o.reply.toLowerCase())).size !== read.length) throw new Refused("options");
      return { card: "question", id, question, reason: object.reason, options: read };
    }
    default:
      throw new Refused("card");
  }
}

/// The card a fence's body describes, or why it is refused.
export function parseChatCard(body: string): ChatCardResult {
  if (new TextEncoder().encode(body).length > MAX_BODY_BYTES) return { ok: false, refusal: "json" };
  let object: unknown;
  try {
    object = JSON.parse(body);
  } catch {
    return { ok: false, refusal: "json" };
  }
  if (typeof object !== "object" || object === null || Array.isArray(object)) return { ok: false, refusal: "json" };
  try {
    return { ok: true, card: read(object as Record<string, unknown>) };
  } catch (error) {
    if (error instanceof Refused) return { ok: false, refusal: error.field };
    throw error;
  }
}

/// What a client without the card's kind shows instead of the fence.
export function chatCardMarkdown(card: ChatCard): string {
  switch (card.card) {
    case "screen": {
      const host = card.address ?? card.machine;
      return `Screen Sharing: [${card.machine}](vnc://${host})` + (card.note ? ` · ${card.note}` : "");
    }
    case "preview":
      return `[${card.title ?? new URL(card.url).hostname}](${card.url})`;
    case "compare": {
      const cell = (text: string) => text.replaceAll("|", "\\|");
      const lines: string[] = [];
      if (card.title) lines.push(`**${card.title}**`, "");
      lines.push(`| | ${card.columns.map(cell).join(" | ")} |`);
      lines.push("|" + "---|".repeat(card.columns.length + 1));
      for (const row of card.rows) {
        const shots = card.columns.map((column, i) => `![${cell(row.label)} · ${cell(column)}](${row.shots[i]})`);
        lines.push(`| ${cell(row.label)} | ${shots.join(" | ")} |`);
      }
      return lines.join("\n");
    }
    case "question": {
      const replies = card.options.map((o) => `\`${o.reply}\``);
      const list =
        replies.length > 1 ? `${replies.slice(0, -1).join(", ")} or ${replies[replies.length - 1]}` : replies.join("");
      return `**${card.question}**\nReply ${list}.`;
    }
  }
}

/// Whether a code fence's info string names a card.
export function isChatCardFence(lang: string): boolean {
  return lang.trim() === CHAT_CARD_FENCE;
}

/// A closed card fence's Markdown, or undefined when its body is no card (the fence then stays code).
export function chatCardFallback(body: string): string | undefined {
  const result = parseChatCard(body);
  return result.ok ? chatCardMarkdown(result.card) : undefined;
}
