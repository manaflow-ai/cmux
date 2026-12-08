/// Cloud v2: the person writes the next prompt of a chat whose machine may sleep (paused when idle, by us or by
/// its provider). The first key asks the bridge to wake it (`cloud_wake`, cloud-ts/apps/cmux-bridge/src/extras.ts),
/// so the machine is up by the time the prompt is sent. Focusing or showing the chat wakes it earlier through acpmux
/// (`_acpmux/attach` / `_acpmux/view` -> `hub/idle.rs` `wake_cloud_v2`); a sent prompt wakes it too.
///
/// A hint: nothing waits for it, nothing is shown for it (the chat's machine line already says what the machine
/// does), and a failure is silent: the backend may not know the ask yet, and the prompt wakes the machine anyway.
/// One ask a chat at most every CLOUD_V2_TYPE_WAKE_EVERY_MS: an awake machine costs the backend nothing, and a
/// machine that went back to sleep under a long draft is woken again.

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
    if (!sessionId || !text.trim()) return;
    const at = this.now();
    const last = this.asked.get(sessionId);
    if (last !== undefined && at - last < CLOUD_V2_TYPE_WAKE_EVERY_MS) return;
    let pending: Promise<unknown> | undefined;
    try {
      pending = this.port.ask(sessionId);
    } catch {
      // Never the composer's to hear of; still back off for the window.
      this.asked.set(sessionId, at);
      return;
    }
    // No client connected yet: do not poison the cooldown before an ask was sent.
    if (!pending) return;
    this.asked.set(sessionId, at);
    void pending.then(undefined, () => {});
  }
}
