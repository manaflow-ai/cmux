import type { ComposerAttachment } from "./attachments";

type ComposerRestoreHandle = {
  restore(text: string, attachments: ComposerAttachment[]): void;
  restoreAll?(items: readonly HeldBackPrompt[]): void;
};

type ComposerQuoteHandle = {
  quoteReply(markdown: string): void;
};

type HeldBackPrompt = { text: string; attachments: ComposerAttachment[] };

/// Preserves per-item batches stored in `heldBack` when the composer unmounts mid-pull so replay
/// restores each item's annotations, skills, marks, and duplicates intact.
const batchedPrompts = new WeakMap<HeldBackPrompt, readonly HeldBackPrompt[]>();

/// Restore a prompt after an async queue action, preserving it while the composer is unmounted.
export function restoreComposerDraft(
  composer: { current: ComposerRestoreHandle | null },
  heldBack: { current: HeldBackPrompt[] | undefined },
  text: string,
  attachments: ComposerAttachment[],
): void {
  const handle = composer.current;
  if (handle) {
    handle.restore(text, attachments);
    return;
  }
  const prev = heldBack.current;
  heldBack.current = prev ? [...prev, { text, attachments }] : [{ text, attachments }];
}

/// Restore multiple pulled queue prompts at once in queue order without dropping duplicate texts.
export function restoreComposerPrompts(
  composer: { current: ComposerRestoreHandle | null },
  heldBack: { current: HeldBackPrompt[] | undefined },
  items: readonly HeldBackPrompt[],
): void {
  if (!items.length) return;
  const handle = composer.current;
  if (handle?.restoreAll) {
    handle.restoreAll(items);
    return;
  }
  let text = "";
  const attachments: ComposerAttachment[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.text.trim()) text = text ? `${text}\n\n${item.text}` : item.text;
    for (let j = 0; j < item.attachments.length; j += 1) attachments.push(item.attachments[j]!);
  }
  if (handle) {
    handle.restore(text, attachments);
    return;
  }
  const entry: HeldBackPrompt = { text, attachments };
  batchedPrompts.set(entry, items.slice());
  const prev = heldBack.current;
  heldBack.current = prev ? [...prev, entry] : [entry];
}

/// Queue removal can finish after another chat has taken the same composer.
/// Keep returns with the originating chat in this pane until its own editor is mounted.
export class QueueReturns {
  private waiting = new Map<string, HeldBackPrompt[]>();
  private chat: string | undefined;
  private deliver: ((items: readonly HeldBackPrompt[]) => void) | undefined;

  get pending(): boolean {
    return this.waiting.size > 0;
  }

  detach(): void {
    this.chat = undefined;
    this.deliver = undefined;
  }

  show(chat: string, deliver: (items: readonly HeldBackPrompt[]) => void): void {
    this.chat = chat;
    this.deliver = deliver;
    const items = this.waiting.get(chat);
    if (!items) return;
    this.waiting.delete(chat);
    deliver(items);
  }

  put(chat: string, items: readonly HeldBackPrompt[]): void {
    if (!items.length) return;
    if (this.chat === chat && this.deliver) {
      this.deliver(items);
      return;
    }
    let list = this.waiting.get(chat);
    if (!list) {
      list = [];
      this.waiting.set(chat, list);
    }
    for (let i = 0; i < items.length; i += 1) list.push(items[i]!);
  }
}

/// Quote in Reply while the composer is away (a Sandboxed receipt, a handoff review): the quote
/// waits, in the order picked, and goes in after the draft when the composer comes back.
export function quoteIntoComposer(
  composer: { current: ComposerQuoteHandle | null },
  heldQuotes: { current: string[] | undefined },
  markdown: string,
): void {
  const handle = composer.current;
  if (handle) {
    handle.quoteReply(markdown);
    return;
  }
  const prev = heldQuotes.current;
  heldQuotes.current = prev ? [...prev, markdown] : [markdown];
}

/// A composer mounted: what waited for it goes in, once. Held-back prompts first (a restore puts
/// its prompt ahead of the draft), then held quotes, which append after it.
export function replayHeldForComposer(
  handle: (ComposerRestoreHandle & ComposerQuoteHandle) | null,
  heldBack: { current: HeldBackPrompt[] | undefined },
  heldQuotes: { current: string[] | undefined },
): void {
  if (!handle) return;
  const waiting = heldBack.current;
  heldBack.current = undefined;
  if (waiting) {
    for (let i = 0; i < waiting.length; i += 1) {
      const back = waiting[i]!;
      const batch = batchedPrompts.get(back);
      if (batch && handle.restoreAll) handle.restoreAll(batch);
      else handle.restore(back.text, back.attachments);
    }
  }
  const quotes = heldQuotes.current;
  heldQuotes.current = undefined;
  if (quotes) {
    for (let i = 0; i < quotes.length; i += 1) handle.quoteReply(quotes[i]!);
  }
}

/// A composer that went while its editor was still being made hands back the quotes it had taken:
/// they go into the composer there is now, or wait (ahead of any picked since) for the next one.
export function handBackQuotes(
  composer: { current: ComposerQuoteHandle | null },
  heldQuotes: { current: string[] | undefined },
  quotes: string[],
): void {
  if (!quotes.length) return;
  const handle = composer.current;
  if (handle) {
    for (let i = 0; i < quotes.length; i += 1) handle.quoteReply(quotes[i]!);
    return;
  }
  const prev = heldQuotes.current;
  heldQuotes.current = prev ? quotes.concat(prev) : quotes.slice();
}
