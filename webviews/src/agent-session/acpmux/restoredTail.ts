// The native document resource names the restored tab before the daemon handshake answers.
// This context only selects retained history to paint; connection identity still comes from ready.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { AcpmuxDirectClient } from "./direct";
import type { AcpmuxSnapshot } from "./model";
import { keepHandedTail, keptTail, observeHostTail } from "./tailCache";

const RESTORED_CHAT = "__cmuxRestoredChat";
const RESTORED_TAIL = "__cmuxRestoredTail";
const RESTORED_EVENT = "cmux-restored-chat";

export type InlineRestoredTail = {
  session: string;
  snapshot: AcpmuxSnapshot;
  keptRunning: boolean;
};

/// The chat the native document names (the tab's bound chat, set before the handshake), if any.
export function restoredChatSession(): string | undefined {
  if (typeof window === "undefined") return undefined;
  const session = (window as unknown as Record<string, unknown>)[RESTORED_CHAT];
  return typeof session === "string" && session ? session : undefined;
}

/// Reads the retained tail inlined by `__snapshot/chat.js`, seeds `tailCache` so `direct.ts` also
/// hits memory with zero `chat.tail.get` IPC round trip, and builds the initial snapshot
/// synchronously for render 1. Returns `undefined` when absent, malformed, or empty.
export function consumeInlineRestoredTail(session?: string): InlineRestoredTail | undefined {
  if (typeof window === "undefined") return undefined;
  const target = session ?? restoredChatSession();
  if (!target) return undefined;
  const globals = window as unknown as Record<string, unknown>;
  const raw = globals[RESTORED_TAIL];
  if (raw === undefined || raw === null) return undefined;
  delete globals[RESTORED_TAIL];
  keepHandedTail(target, raw);
  const tail = keptTail(target);
  if (!tail) return undefined;
  const snapshot = AcpmuxDirectClient.retainedSnapshot(target, tail);
  if (!snapshot?.rows.length) return undefined;
  return { session: target, snapshot, keptRunning: tail.summary?.status === "running" };
}

/// `draw` gets the tail's rows and whether the chat was running when it was kept: the rows say
/// nothing of what it does now (`retainedSnapshot` strips its status), so they never draw it working.
export function watchRestoredTail(draw: (snapshot: AcpmuxSnapshot, keptRunning: boolean) => void): () => void {
  const doc = typeof document === "undefined" ? undefined : document;
  let stopRead: (() => void) | undefined;
  let stopVisibility: (() => void) | undefined;
  let attached = false;
  let requested = false;
  let disposed = false;

  const detach = () => {
    if (!attached) return;
    window.removeEventListener(RESTORED_EVENT, read);
    attached = false;
  };
  const stopListening = () => {
    detach();
    stopVisibility?.();
    stopVisibility = undefined;
  };
  const read = () => {
    const session = restoredChatSession();
    if (disposed || requested || !session) return;
    requested = true;
    stopListening();
    const inline = consumeInlineRestoredTail(session);
    if (inline) {
      draw(inline.snapshot, inline.keptRunning);
      return;
    }
    stopRead = observeHostTail(session, (tail) => {
      const snapshot = AcpmuxDirectClient.retainedSnapshot(session, tail);
      if (snapshot?.rows.length) draw(snapshot, tail.summary?.status === "running");
    });
  };
  const attach = () => {
    if (attached || requested || disposed) return;
    window.addEventListener(RESTORED_EVENT, read);
    attached = true;
  };

  read();
  if (!requested) {
    if (!isPageHidden(doc)) attach();
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (disposed || requested) {
        stopListening();
        return;
      }
      if (hidden) {
        detach();
      } else {
        attach();
        read();
      }
    }, doc);
  }
  return () => {
    disposed = true;
    stopListening();
    stopRead?.();
  };
}
