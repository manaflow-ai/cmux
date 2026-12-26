import { useEffect, useState } from "react";
import type { Item } from "../../transcript.ts";
import { idOf, list, type MacLink, rec, Refusal, words } from "./mac.ts";

// The agent chats of an own Mac, read and prompted through its session (the `mobile-chat-*`
// commands). They carry text only and no live stream: an open chat is asked for what is new.
// The Mac keeps the chats of incognito workspaces out of them.

/** What `identify` says when the session serves these commands. */
const CAPABILITY = "cloud_chat_relay.v1";
export const hasChats = (link: MacLink) => link.capabilities.has(CAPABILITY);

/** `state`: running, waiting (for an answer that only the Mac can give), ready, idle, … */
export type MacChat = { id: string; title: string; state: string; at: number | null };
type Message = { seq: number; role: "user" | "assistant"; text: string; at: number };
type Sent = { id: string; text: string; at: number; after: number; error?: string };

/** The Mac answers at most this many records at once. */
const PAGE = 200;
/** A page this long can have been cut by its size, so its length does not say that the chat starts there. */
const LONG_PAGE_CHARS = 200_000;
/** An answer comes as many small records: a chat opens with up to this many pages, until two prompts are in it. */
const FIRST_PAGES = 5;
const LIST = 50;
const LIST_MS = 5_000;
const RUNNING_MS = 2_000;
const RESTING_MS = 5_000;
/** The Mac itself waits up to 10 s for each of its steps. */
const PATIENCE_MS = 45_000;

export function readChats(data: unknown): MacChat[] {
  return list(rec(data).sessions).flatMap((s) => {
    const id = words(s.id);
    return id ? [{ id, title: words(s.title) || "Chat", state: words(s.state) || "unknown", at: idOf(s.updated_at) }] : [];
  });
}

function readMessages(data: unknown): Message[] {
  return list(rec(data).messages).flatMap((m) => {
    const seq = /^\d+$/.test(String(m.id)) ? idOf(Number(m.id)) : null;
    const { role, text } = m;
    return seq !== null && (role === "user" || role === "assistant") && typeof text === "string" ? [{ seq, role, text, at: idOf(m.created_at) ?? 0 }] : [];
  });
}

/**
 * The transcript's items: the pieces of one answer joined. The records do not say where an agent
 * used a tool between two sentences; a finished sentence, a pause and a capital letter do.
 */
export function toItems(messages: readonly Message[], sent: readonly Sent[] = []): Item[] {
  const items: Item[] = [];
  let at = 0;
  for (const m of messages) {
    const last = items.at(-1);
    if (m.role === "user") items.push({ k: "user", key: `m${m.seq}`, ts: m.at, text: m.text, attachments: [] });
    else if (last?.k === "text") last.text += (m.at - at >= 1_000 && /[.:!?]$/.test(last.text) && /^\p{Lu}/u.test(m.text) ? "\n\n" : "") + m.text;
    else items.push({ k: "text", key: `m${m.seq}`, text: m.text });
    at = m.at;
  }
  for (const s of sent) {
    items.push({ k: "user", key: s.id, ts: s.at, text: s.text, attachments: [], pending: true });
    if (s.error) items.push({ k: "note", key: `${s.id}:error`, text: s.error });
  }
  return items;
}

/** A refusal in the page's words. */
const said = (r: Refusal) => (r.message === "unknown session" ? "This chat is not on this Mac now." : r.code === "unavailable" || r.code === "timeout" ? "The agents on this Mac do not answer." : r.message);
/** The Mac did not say that the prompt was refused: it can have the prompt. */
const unsure = (e: unknown) => !(e instanceof Refusal) || e.code === "timeout" || e.code === "unavailable";

/** One open chat. It keeps what it has while the connection is lost, and goes on after it. */
export class ChatView {
  items: Item[] = [];
  loaded = false;
  /** There can be older messages. */
  more = false;
  error = "";
  running = false;
  private messages: Message[] = [];
  private sent: Sent[] = [];
  private timer: ReturnType<typeof setTimeout> | undefined;
  private over = false;
  private busy = false;
  private again = false;

  constructor(
    private readonly link: MacLink,
    readonly id: string,
    private readonly changed: () => void,
  ) {
    void this.poll();
  }

  private async page(at: { before_seq?: number; after_seq?: number }): Promise<Message[]> {
    return readMessages(await this.link.ask("mobile-chat-history", { session_id: this.id, limit: PAGE, kinds: ["user_message", "agent_message_chunk"], ...at }, PATIENCE_MS));
  }
  private show() {
    if (this.over) return;
    this.items = toItems(this.messages, this.sent);
    this.changed();
  }
  private takeOlder(got: Message[]) {
    this.messages = [...got, ...this.messages];
    this.more = got.length >= PAGE || got.reduce((n, m) => n + m.text.length, 0) > LONG_PAGE_CHARS;
  }

  /** Reads what is new, then asks again later. One read at a time: a call during one makes it read once more. */
  async poll(): Promise<void> {
    if (this.busy) return void (this.again = true);
    clearTimeout(this.timer);
    this.busy = true;
    try {
      if (this.link.state.k === "open" && !globalThis.document?.hidden) await this.read();
    } catch (error) {
      if (error instanceof Refusal) {
        this.error = said(error);
        this.show();
      } // else the connection was lost, and the page says so
    }
    this.busy = false;
    if (this.over) return;
    const now = this.again;
    this.again = false;
    this.timer = setTimeout(() => void this.poll(), now ? 0 : this.running ? RUNNING_MS : RESTING_MS);
  }
  private async read() {
    if (!this.loaded) {
      const first = await this.page({});
      this.messages = [];
      this.takeOlder(first);
      for (let n = 1; n < FIRST_PAGES && this.more && this.messages.filter((m) => m.role === "user").length < 2; n++) this.takeOlder(await this.page({ before_seq: this.messages[0]!.seq }));
      this.loaded = true;
    } else {
      const last = this.last();
      const got = (await this.page({ after_seq: last })).filter((m) => m.seq > last);
      if (!got.length && !this.error) return;
      this.messages = [...this.messages, ...got];
      if (got.length >= PAGE) this.again = true;
      // A prompt of this page that the chat has now is the chat's own message.
      for (const m of got) {
        const at = m.role === "user" ? this.sent.findIndex((s) => m.seq > s.after && s.text === m.text) : -1;
        if (at >= 0) this.sent = this.sent.filter((_, i) => i !== at);
      }
    }
    this.error = "";
    this.show();
  }
  private last = () => this.messages.at(-1)?.seq ?? 0;

  async older(): Promise<void> {
    const before = this.messages[0]?.seq;
    if (before === undefined || !this.more) return;
    const got = await this.page({ before_seq: before }).catch(() => null);
    if (!got || this.messages[0]?.seq !== before) return;
    this.takeOlder(got);
    this.show();
  }

  async send(text: string): Promise<void> {
    const prompt: Sent = { id: crypto.randomUUID(), text, at: Date.now(), after: this.last() };
    this.sent = [...this.sent, prompt];
    this.show();
    try {
      await this.link.ask("mobile-chat-send", { session_id: this.id, text, prompt_id: prompt.id }, PATIENCE_MS);
    } catch (error) {
      // It is never sent again by itself.
      this.fail(prompt, !unsure(error) ? `Not sent: ${said(error as Refusal)}` : "Your Mac did not confirm this message. It can still appear. Look at the chat before you send it again.");
    }
    void this.poll();
  }
  private fail(prompt: Sent, error: string) {
    this.sent = this.sent.map((s) => (s.id === prompt.id ? { ...s, error } : s));
    this.show();
  }

  close() {
    this.over = true;
    clearTimeout(this.timer);
  }
}

/** The newest chats of a Mac, asked again while the page shows them. */
export function useChats(link: MacLink): { chats: MacChat[] | null; error: string } {
  const [got, setGot] = useState<{ chats: MacChat[] | null; error: string }>({ chats: null, error: "" });
  const open = link.state.k === "open" && hasChats(link);
  useEffect(() => {
    if (!open) return;
    let over = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const read = async () => {
      if (!document.hidden)
        try {
          const chats = readChats(await link.ask("mobile-chat-sessions", { limit: LIST }, PATIENCE_MS));
          if (!over) setGot({ chats, error: "" });
        } catch (error) {
          if (!over && error instanceof Refusal) setGot((g) => ({ ...g, error: said(error) }));
        }
      if (!over) timer = setTimeout(() => void read(), LIST_MS);
    };
    void read();
    return () => {
      over = true;
      clearTimeout(timer);
    };
  }, [link, open]);
  return got;
}
