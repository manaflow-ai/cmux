// The native document resource names the restored tab before the daemon handshake answers.
// This context only selects retained history to paint; connection identity still comes from ready.
import { AcpmuxDirectClient } from "./direct";
import type { AcpmuxSnapshot } from "./model";
import { observeHostTail } from "./tailCache";
import { seedTaken, takeBootSeed, type ReadSeed } from "./chatSnapshot/dataSeed";

const RESTORED_CHAT = "__cmuxRestoredChat";
const RESTORED_EVENT = "cmux-restored-chat";

/// The chat the native document names (the tab's bound chat, set before the handshake), if any.
export function restoredChatSession(): string | undefined {
  const session = (window as unknown as Record<string, unknown>)[RESTORED_CHAT];
  return typeof session === "string" && session ? session : undefined;
}

/// `draw` gets the tail's rows and whether the chat was running when it was kept: the rows say
/// nothing of what it does now (`retainedSnapshot` strips its status), so they never draw it working.
/// A render seed served for the chat (chatSnapshot/dataSeed.ts) draws instead, with `seed`: it is what the
/// chat showed at the quit, rows, heights and place, and a host tail adds nothing to it before the attach.
export function watchRestoredTail(
  draw: (snapshot: AcpmuxSnapshot, keptRunning: boolean, seed?: ReadSeed) => void,
): () => void {
  let stopRead: (() => void) | undefined;
  let requested = false;
  const read = () => {
    const session = (window as unknown as Record<string, unknown>)[RESTORED_CHAT];
    if (requested || typeof session !== "string" || !session) return;
    // The page drew this chat's seed at its first render: nothing to read.
    if (seedTaken(session)) return;
    const seed = takeBootSeed();
    if (seed && seed.sessionId === session) {
      requested = true;
      draw(seed.snapshot, false, seed);
      return;
    }
    requested = true;
    stopRead = observeHostTail(session, (tail) => {
      const snapshot = AcpmuxDirectClient.retainedSnapshot(session, tail);
      if (snapshot?.rows.length) draw(snapshot, tail.summary?.status === "running");
    });
  };
  window.addEventListener(RESTORED_EVENT, read);
  read();
  return () => {
    stopRead?.();
    window.removeEventListener(RESTORED_EVENT, read);
  };
}
