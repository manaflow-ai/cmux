/// Cloud v2: the person writes the next prompt of a chat whose machine may sleep (paused when idle, by us or by
/// its provider). The first key asks the bridge to wake it (`cloud_wake`, cloud-ts/apps/cmux-bridge/src/extras.ts),
/// so the machine is up by the time the prompt is sent. A sent prompt wakes it too; this only starts sooner.
///
/// A hint: nothing waits for it, nothing is shown for it (the chat's machine line already says what the machine
/// does), and a failure is silent: the backend may not know the ask yet, and the prompt wakes the machine anyway.
/// One ask a chat at most every CLOUD_V2_TYPE_WAKE_EVERY_MS: an awake machine costs the backend nothing, and a
/// machine that went back to sleep under a long draft is woken again.
///
/// The chat coming in front (its workspace focused, its tab shown, the window focused) asks too, through the same
/// window (`shown`): the machine starts waking before the first key, so the prompt does not wait for it (cmux#76271).
/// Asking for an awake machine whose link is quiet has the backend check it, which is also how a stale link is found
/// before the prompt meets it.

export const CLOUD_V2_TYPE_WAKE_EVERY_MS = 30_000;

export type CloudV2TypeWakePort = {
  /// Asks the bridge of chat `sessionId` to wake its machine; rejects when it could not be asked.
  ask(sessionId: string): Promise<unknown> | undefined;
};

export class CloudV2TypeWake {
  private readonly asked = new Map<string, number>();

  constructor(
    private readonly port: CloudV2TypeWakePort,
    private readonly now: () => number = Date.now,
  ) {}

  /// The person typed `text` in the composer of Cloud v2 chat `sessionId`.
  typed(text: string, sessionId: string | undefined): void {
    if (!text.trim()) return;
    this.ask(sessionId);
  }

  /// Cloud v2 chat `sessionId` is in front of the person: its workspace was focused or its tab shown.
  shown(sessionId: string | undefined): void {
    this.ask(sessionId);
  }

  private ask(sessionId: string | undefined): void {
    if (!sessionId) return;
    const at = this.now();
    const last = this.asked.get(sessionId);
    if (last !== undefined && at - last < CLOUD_V2_TYPE_WAKE_EVERY_MS) return;
    this.asked.set(sessionId, at);
    try {
      void this.port.ask(sessionId)?.then(undefined, () => {});
    } catch {
      // Never the composer's to hear of.
    }
  }
}
