import { DaemonAway } from "./acpmux.ts";
import type { MoveDeps } from "./moves.ts";

const FIRST_PAUSE_MS = 1_000;
const LONGEST_PAUSE_MS = 60_000;

/** Holds no process open: once the bridge is gone, the daemon settles the move by itself. */
const pause = (ms: number) => new Promise<void>((done) => void setTimeout(done, ms).unref());

/** `still`: whether the chat is still to be let go; one that left again meanwhile is not. `done`: a later call was heard. */
type Later = { still?: () => boolean; done?: () => void };

/**
 * Lets the chat go on here (`resume`). While the daemon is away nobody hears it, and the chat would stay held for
 * Cloud for as long as this bridge lives: then it is asked again in the background, after growing pauses, until the
 * daemon answers. Any answer ends it, a refusal too: the hold is then another's. Rejects with what the first call said.
 */
export async function letGo(d: MoveDeps, sessionId: string, o: { move?: string } = {}, later: Later = {}): Promise<void> {
  try {
    await d.local.resume(sessionId, o);
  } catch (e) {
    if (e instanceof DaemonAway) void letGoLater(d, sessionId, o, later).catch((x) => d.log?.(`resume ${sessionId}: ${(x as Error).message}`));
    throw e;
  }
}

async function letGoLater(d: MoveDeps, sessionId: string, o: { move?: string }, later: Later): Promise<void> {
  for (let ms = FIRST_PAUSE_MS; ; ms = Math.min(ms * 2, LONGEST_PAUSE_MS)) {
    await (d.pause ?? pause)(ms);
    if (later.still?.() === false) return;
    try {
      await d.local.resume(sessionId, { ...o, once: true });
    } catch (e) {
      if (e instanceof DaemonAway) continue;
      throw e;
    }
    d.log?.(`resume ${sessionId}: the agent daemon is back, the chat goes on here`);
    later.done?.();
    return;
  }
}
