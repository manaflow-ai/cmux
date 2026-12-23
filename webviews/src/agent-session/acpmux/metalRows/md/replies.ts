// Every Markdown the drawn rows show, by the row it is in: read once, and again when its text, what it is drawn
// with or an answer it was read by is another.
import type { DrawnMarkdown } from "../../conversation/markdownReads";
import type { MarkdownEnv } from "./reading";
import { Reply } from "./reply";

/** The Markdown of the drawn row `id`. */
export type Words = DrawnMarkdown & { id: string };

export class Replies {
  private readonly all = new Map<string, Reply>();
  /** Those another answer could change. */
  private readonly open = new Set<Reply>();

  /** Reads `words` of the transcript's row `row`, until `over` at most; undefined when some are left to read,
   * for another call. */
  read(words: Words, row: string, env: MarkdownEnv, over: () => boolean): Reply | undefined {
    let reply = this.all.get(words.id);
    if (!reply) this.all.set(words.id, (reply = new Reply(row)));
    if (!reply.read({ ...words, env }, over)) return undefined;
    if (reply.waits) this.open.add(reply);
    else this.open.delete(reply);
    return reply;
  }

  of(id: string): Reply | undefined {
    return this.all.get(id);
  }

  /** The Markdown another answer could change. */
  waiting(): Reply[] {
    return [...this.open];
  }

  /** The reader is near the row: what it is drawn without is asked for. */
  near(id: string): void {
    this.all.get(id)?.come();
  }

  forget(id: string): void {
    this.open.delete(this.all.get(id)!);
    this.all.delete(id);
  }
}
