import { mkdirSync } from "node:fs";
import { join } from "node:path";
import type { AgentHost, AgentSession, ConfigPatch, Emit, PromptOpts, StartOpts } from "./types.ts";

/**
 * A deterministic stand-in for a model-backed harness: it answers with the prompt's words
 * as text deltas. It isolates the platform's own overhead from model latency in benches.
 * ECHO_FIRST_TOKEN_MS / ECHO_TOKEN_MS simulate model timing when wanted.
 * "Ask permission: TITLE" shows a permission card (allow / deny) and answers with the choice.
 * "Ask question: TITLE" asks for a text and answers with it; each answer that arrives is one `resolved`.
 * ECHO_SETTINGS=1 gives it a model to set; each change that arrives is one `config`.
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
    let asked = 0;
    let answer: ((optionId: string) => void) | null = null;
    let reply: ((text: string) => void) | null = null;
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
      let say = item.text.startsWith("Reply with exactly: ") ? item.text.slice(20) : `echo: ${item.text}`;
      if (item.text.startsWith("Ask permission: ")) {
        const id = `perm-${++asked}`;
        emit({ t: "permission", id, title: item.text.slice(16), options: [{ id: "allow", label: "Allow" }, { id: "deny", label: "Deny" }] });
        const choice = await new Promise<string>((res) => {
          answer = res;
        });
        answer = null;
        say = choice === "cancelled" ? "" : choice === "allow" ? "allowed" : "denied";
      }
      if (item.text.startsWith("Ask question: ")) {
        emit({ t: "question", id: `question-${++asked}`, message: item.text.slice(14), fields: [{ key: "text", kind: "text" }] });
        say = await new Promise<string>((res) => {
          reply = res;
        });
        reply = null;
      }
      const words = say.split(/(\s+)/);
      for (const w of words) {
        if (cancelled) break;
        if (w) emit({ t: "text", text: w });
        if (tokMs) await Bun.sleep(tokMs);
      }
      emit({ t: "turn_end", id: item.id, stop: cancelled ? "cancelled" : "end_turn" });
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
        answer?.("cancelled");
        reply?.("");
        if (queue.length) {
          queue = [];
          emitQueue();
        }
      },
      answerPermission(_requestId, optionId) {
        answer?.(optionId);
      },
      answerQuestion(requestId, action, content) {
        emit({ t: "resolved", id: requestId, kind: "question", outcome: action });
        reply?.(String(content?.text ?? ""));
      },
      ...(process.env.ECHO_SETTINGS === "1" ? { configure: async (patch: ConfigPatch) => emit({ t: "config", options: { model: patch.model } }) } : {}),
      unqueue(promptId: string) {
        const n = queue.length;
        queue = queue.filter((q) => q.id !== promptId);
        if (queue.length !== n) emitQueue();
      },
      close() {},
    };
    return { session, warmHit: true };
  }
}
