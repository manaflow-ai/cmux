import { mkdirSync } from "node:fs";
import { join } from "node:path";
import type { AgentHost, AgentSession, Emit, PromptOpts, StartOpts } from "./types.ts";

/**
 * A deterministic stand-in for a model-backed harness: it answers with the prompt's words
 * as text deltas. It isolates the platform's own overhead from model latency in benches.
 * ECHO_FIRST_TOKEN_MS / ECHO_TOKEN_MS simulate model timing when wanted.
 */
export class EchoHost implements AgentHost {
  readonly kind = "echo" as const;
  ready = Number.POSITIVE_INFINITY;
  constructor(private readonly chatsDir: string) {}
  fill(): void {}
  shutdown(): void {}

  async start(opts: StartOpts, emit: Emit): Promise<{ session: AgentSession; warmHit: boolean }> {
    const cwd = opts.cwd ?? join(this.chatsDir, opts.sessionId);
    mkdirSync(cwd, { recursive: true });
    const firstMs = Number(process.env.ECHO_FIRST_TOKEN_MS ?? 0);
    const tokMs = Number(process.env.ECHO_TOKEN_MS ?? 0);
    let cancelled = false;
    // Like an ACP session: one turn at a time, prompts sent meanwhile wait in a queue, and a
    // steer (echo has no way to take one into a turn) interrupts the turn and runs next.
    type Item = { id?: string; text: string };
    let queue: Item[] = [];
    let busy = false;
    const emitQueue = () => emit({ t: "queue", items: queue.map((q) => ({ id: q.id ?? "", text: q.text })) });
    const turn = async (item: Item) => {
      cancelled = false;
      emit(item.id ? { t: "turn_start", id: item.id } : { t: "turn_start" });
      if (firstMs) await Bun.sleep(firstMs);
      const words = (item.text.startsWith("Reply with exactly: ") ? item.text.slice(20) : `echo: ${item.text}`).split(/(\s+)/);
      for (const w of words) {
        if (cancelled) break;
        if (w) emit({ t: "text", text: w });
        if (tokMs) await Bun.sleep(tokMs);
      }
      emit({ t: "turn_end", stop: cancelled ? "cancelled" : "end_turn" });
    };
    const session: AgentSession = {
      cwd,
      async prompt(text: string, opts: PromptOpts = {}) {
        const item: Item = { id: opts.promptId, text };
        if (busy) {
          if (opts.steer) {
            queue.unshift(item);
            cancelled = true;
          } else queue.push(item);
          return emitQueue();
        }
        busy = true;
        emit({ t: "status", status: "working" });
        for (let next: Item | undefined = item; next; next = queue.shift()) {
          if (next !== item) emitQueue();
          await turn(next);
        }
        busy = false;
        emit({ t: "status", status: "idle" });
      },
      cancel() {
        cancelled = true;
        if (queue.length) {
          queue = [];
          emitQueue();
        }
      },
      unqueue(promptId: string) {
        const n = queue.length;
        queue = queue.filter((q) => q.id !== promptId);
        if (queue.length !== n) emitQueue();
      },
      answerPermission() {},
      close() {},
    };
    return { session, warmHit: true };
  }
}
