// Engine-neutral transport for the pane protocol (spec: "Transports (one interface)").
// A transport moves whole messages: a string is one JSON envelope, a Uint8Array is one
// binary stream frame. Typed calls, subscriptions, handles and streams live in Session
// and never see the transport kind.

export type TransportMessage = string | Uint8Array;

export interface TransportCloseInfo {
  /** Engine close code when the engine has one (WebSocket close code, for example). */
  code?: number;
  reason?: string;
}

export interface Transport {
  send(msg: TransportMessage): void;
  /**
   * Optional: sends several messages in one engine operation, in order. Session calls it once
   * per tick when more than one message is queued. Only transports whose peer unpacks the
   * batch implement it; WebSocket does not, since every frame is a separate message anyway.
   */
  sendBatch?(msgs: readonly TransportMessage[]): void;
  /** Returns an unsubscribe function. Messages that arrive before the first listener are queued. */
  onMessage(cb: (msg: TransportMessage) => void): () => void;
  /** Fires once. A listener added after close fires on the next microtask. */
  onClose(cb: (info: TransportCloseInfo) => void): () => void;
  close(): void;
  readonly closed: boolean;
}

export class TransportClosedError extends Error {
  constructor(message = "transport is closed") {
    super(message);
    this.name = "TransportClosedError";
  }
}

/**
 * Shared bookkeeping for adapters: listener sets, a queue for messages that arrive before
 * anyone listens (an adapter often receives its first host push before Session attaches),
 * and close-once semantics. Adapters call `deliver` and `finish`, and implement `sendRaw`
 * and `closeRaw`.
 */
const NOOP_UNSUBSCRIBE = () => {};

export abstract class BaseTransport implements Transport {
  private readonly messageListeners = new Set<(msg: TransportMessage) => void>();
  private messageListenersSnapshot: ((msg: TransportMessage) => void)[] | null = null;
  private readonly closeListeners = new Set<(info: TransportCloseInfo) => void>();
  private readonly pending: TransportMessage[] = [];
  private closeInfo: TransportCloseInfo | null = null;

  get closed(): boolean {
    return this.closeInfo !== null;
  }

  send(msg: TransportMessage): void {
    if (this.closeInfo) throw new TransportClosedError();
    this.sendRaw(msg);
  }

  onMessage(cb: (msg: TransportMessage) => void): () => void {
    this.messageListeners.add(cb);
    this.messageListenersSnapshot = null;
    if (this.pending.length > 0) {
      const queued = this.pending.splice(0);
      for (let i = 0; i < queued.length; i += 1) cb(queued[i]!);
    }
    return () => {
      if (this.messageListeners.delete(cb)) this.messageListenersSnapshot = null;
    };
  }

  onClose(cb: (info: TransportCloseInfo) => void): () => void {
    const info = this.closeInfo;
    if (info) {
      queueMicrotask(() => cb(info));
      return NOOP_UNSUBSCRIBE;
    }
    this.closeListeners.add(cb);
    return () => {
      this.closeListeners.delete(cb);
    };
  }

  close(): void {
    if (this.closeInfo) return;
    try {
      this.closeRaw();
    } finally {
      this.finish({ reason: "closed locally" });
    }
  }

  protected deliver(msg: TransportMessage): void {
    if (this.closeInfo) return;
    const size = this.messageListeners.size;
    if (size === 0) {
      this.pending.push(msg);
      return;
    }
    if (size === 1) {
      for (const cb of this.messageListeners) {
        cb(msg);
        return;
      }
    }
    if (this.messageListenersSnapshot === null) {
      this.messageListenersSnapshot = Array.from(this.messageListeners);
    }
    const snapshot = this.messageListenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!(msg);
  }

  protected finish(info: TransportCloseInfo): void {
    if (this.closeInfo) return;
    this.closeInfo = info;
    this.pending.length = 0;
    const closeSize = this.closeListeners.size;
    let singleClose: ((info: TransportCloseInfo) => void) | undefined;
    let listeners: ((info: TransportCloseInfo) => void)[] | null = null;
    if (closeSize === 1) {
      for (const cb of this.closeListeners) {
        singleClose = cb;
        break;
      }
    } else if (closeSize > 1) {
      listeners = Array.from(this.closeListeners);
    }
    this.closeListeners.clear();
    this.messageListeners.clear();
    this.messageListenersSnapshot = null;
    if (singleClose) {
      singleClose(info);
    } else if (listeners) {
      for (let i = 0; i < listeners.length; i += 1) listeners[i]!(info);
    }
  }

  protected abstract sendRaw(msg: TransportMessage): void;
  protected abstract closeRaw(): void;
}

/** Copies a binary payload into a standalone Uint8Array (engines hand out ArrayBuffer, views or Buffers). */
export function toUint8Array(data: ArrayBuffer | ArrayBufferView): Uint8Array {
  if (data instanceof ArrayBuffer) return new Uint8Array(data);
  return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
}
