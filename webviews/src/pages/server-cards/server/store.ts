// The server surfaces' state owner on the page: the app's status, read again on every change event
// and after each of the page's own calls. React reads it through `useSyncExternalStore`; a reply
// older than a newer read is dropped.
import type { PageClient } from "../../shared/pageClient";
import { ServerOps, type ServerIntent, type ServerStatus } from "./types";

const EMPTY_PARAMS: Record<string, unknown> = {};

export class ServerStore {
  private status: ServerStatus | undefined;
  private readonly listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private request = 0;
  private stopChanges?: () => void;
  private stopped = false;

  constructor(private readonly client: PageClient | null) {}

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  getSnapshot = () => this.status;

  /** Follows the app's change events, then reads the status once. */
  async start(): Promise<void> {
    if (!this.client) return;
    try {
      const stop = await this.client.subscribe(ServerOps.changes, () => void this.refresh());
      if (this.stopped) stop();
      else this.stopChanges = stop;
    } catch {
      // Without change events the page still reads on open and after each of its own calls.
    }
    await this.refresh();
  }

  stop(): void {
    this.stopped = true;
    this.stopChanges?.();
    this.stopChanges = undefined;
  }

  async refresh(): Promise<void> {
    if (!this.client) return;
    const id = ++this.request;
    try {
      const status = await this.client.call<ServerStatus>(ServerOps.status, EMPTY_PARAMS);
      if (id === this.request) this.set(status);
    } catch {
      // The last status stays; the next change event reads again.
    }
  }

  /** The switch, Show Pairing Code, Fix, Revoke: the app takes them only from the person's own click or key. */
  send(intent: ServerIntent): Promise<boolean> {
    return this.run(ServerOps.send, intent);
  }

  private async run(op: string, params: unknown): Promise<boolean> {
    if (!this.client) return false;
    try {
      await this.client.call(op, params);
      return true;
    } catch {
      return false;
    } finally {
      void this.refresh();
    }
  }

  private set(status: ServerStatus) {
    this.status = status;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    if (this.listenersSnapshot === null) this.listenersSnapshot = Array.from(this.listeners);
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }
}
