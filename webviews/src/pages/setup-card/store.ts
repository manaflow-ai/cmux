// The Set Up cmux card's store: the host's whole state, read once with `state` and then replaced by
// every `cmux.setup.changed`. Gestures are one call each; the host answers on the stream.
import type { SetupState } from "./setupModel";
import type { PageClient } from "../shared/pageClient";
import { SETUP_OPS } from "./ops";

const EMPTY_PARAMS = {};
const NOOP = () => {};

export class SetupCardStore {
  private state: SetupState | null = null;
  private readonly listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private unsubscribe: (() => void) | null = null;
  private stopped = false;

  constructor(private readonly client: PageClient | null) {}

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  getSnapshot = (): SetupState | null => this.state;

  /** Subscribes first, then reads: a change that lands before the read's answer is newer. */
  async start(): Promise<void> {
    const client = this.client;
    if (!client) return;
    let changed = false;
    const unsubscribe = await client.subscribe<SetupState>(SETUP_OPS.changed, (next) => {
      changed = true;
      this.set(next);
    });
    if (this.stopped) return unsubscribe();
    this.unsubscribe = unsubscribe;
    try {
      const first = await client.call<SetupState>(SETUP_OPS.state, EMPTY_PARAMS);
      if (!changed) this.set(first);
    } catch {
      // The host pushes the state on its next change.
    }
  }

  stop(): void {
    this.stopped = true;
    this.unsubscribe?.();
    this.unsubscribe = null;
  }

  /** A call the host answers on the stream; a refusal (no gesture) changes nothing. */
  send(op: string, params: unknown): void {
    void this.client?.call(op, params).catch(NOOP);
  }

  private set(next: SetupState): void {
    this.state = next;
    const size = this.listeners.size;
    if (size === 0) return;
    if (size === 1) {
      for (const listener of this.listeners) {
        listener();
        return;
      }
    }
    if (this.listenersSnapshot === null) {
      this.listenersSnapshot = Array.from(this.listeners);
    }
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }
}
