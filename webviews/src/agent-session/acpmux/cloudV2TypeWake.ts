/// Cloud v2: the person writes the next prompt of a chat whose machine may sleep (paused when idle, by us or by
/// its provider). The first key asks the bridge to wake it (`cloud_wake`, cloud-ts/apps/cmux-bridge/src/extras.ts),
/// so the machine is up by the time the prompt is sent. A sent prompt wakes it too; this only starts sooner.
///
/// A hint: nothing waits for it, nothing is shown for it (the chat's machine line already says what the machine
/// does), and a failure is silent: the backend may not know the ask yet, and the prompt wakes the machine anyway.
/// Focusing the prompt of such a chat asks too (`focused`): the person is about to write, so the resume starts
/// before the first key and the prompt finds the machine running. Only the chat's own machine is asked, never a
/// view or a hover (a read never wakes a machine, RFD 0144); the platform's idle pause puts it back to sleep.
///
/// One ask a chat at most every CLOUD_V2_TYPE_WAKE_EVERY_MS, focus and keys together: an awake machine costs the backend nothing, and a
/// machine that went back to sleep under a long draft is woken again.

export const CLOUD_V2_TYPE_WAKE_EVERY_MS = 30_000;

export type CloudV2WakeSignal = "typing" | "focus";

export type CloudV2TypeWakePort = {
  /// Asks the bridge of chat `sessionId` to wake its machine, for `signal`; rejects when it could not be asked.
  ask(sessionId: string, signal: CloudV2WakeSignal): Promise<unknown> | undefined;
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
    this.ask(sessionId, "typing");
  }

  /// The person focused the prompt of Cloud v2 chat `sessionId`.
  focused(sessionId: string | undefined): void {
    this.ask(sessionId, "focus");
  }

  private ask(sessionId: string | undefined, signal: CloudV2WakeSignal): void {
    if (!sessionId) return;
    const at = this.now();
    const last = this.asked.get(sessionId);
    if (last !== undefined && at - last < CLOUD_V2_TYPE_WAKE_EVERY_MS) return;
    this.asked.set(sessionId, at);
    try {
      void this.port.ask(sessionId, signal)?.then(undefined, () => {});
    } catch {
      // Never the composer's to hear of.
    }
  }
}
