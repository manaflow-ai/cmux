import { mkdirSync } from "node:fs";
import { join } from "node:path";
import type { AgentHost, AgentSession, Emit, StartOpts } from "./types.ts";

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
    const session: AgentSession = {
      cwd,
      async prompt(text: string) {
        cancelled = false;
        emit({ t: "status", status: "working" });
        if (firstMs) await Bun.sleep(firstMs);
        const words = (text.startsWith("Reply with exactly: ") ? text.slice(20) : `echo: ${text}`).split(/(\s+)/);
        for (const w of words) {
          if (cancelled) break;
          if (w) emit({ t: "text", text: w });
          if (tokMs) await Bun.sleep(tokMs);
        }
        emit({ t: "turn_end", stop: cancelled ? "cancelled" : "end_turn" });
        emit({ t: "status", status: "idle" });
      },
      cancel() {
        cancelled = true;
      },
      answerPermission() {},
      close() {},
    };
    return { session, warmHit: true };
  }
}
