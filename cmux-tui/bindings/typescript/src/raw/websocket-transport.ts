import type {
  DispatchGuard,
  OnDispatched,
  Transport,
  Unsubscribe,
} from "../transport.js";
import { WebSocketLifecycle, resolveWebSocketLimits } from "../internal/websocket-lifecycle.js";
import { CmuxAuthenticationRejectedError } from "./errors.js";

interface WebSocketEventMap {
  open: unknown;
  message: { data: unknown };
  close: { code?: number; reason?: string };
  error: unknown;
}

/** The WebSocket subset used by `WebSocketTransport`. */
export interface WebSocketLike {
  readonly readyState: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  addEventListener?<K extends keyof WebSocketEventMap>(
    type: K,
    listener: (event: WebSocketEventMap[K]) => void,
  ): void;
  removeEventListener?<K extends keyof WebSocketEventMap>(
    type: K,
    listener: (event: WebSocketEventMap[K]) => void,
  ): void;
  on?(type: string, listener: (...args: unknown[]) => void): void;
  off?(type: string, listener: (...args: unknown[]) => void): void;
}

/** A browser- or Node-compatible WebSocket constructor. */
export interface WebSocketConstructor {
  new (url: string | URL, protocols?: string | string[]): WebSocketLike;
}

export interface WebSocketTransportOptions {
  protocols?: string | string[];
  /** Sends the cmux-tui WebSocket authentication preamble before queued protocol requests. */
  authToken?: string;
  /** Called while the server waits for a trusted TUI to approve this connection. */
  onPairingChallenge?(challenge: PairingChallenge): void;
  /** Receives the credential issued after approval for reconnects. */
  onPairingCredential?(credential: string): void;
  /** Called when a supplied token or reconnect credential is rejected. */
  onAuthenticationRejected?(): void;
  /** Inject a compatible constructor such as the Node `ws` package. */
  WebSocket?: WebSocketConstructor;
  maxInboundMessageBytes?: number;
  maxOutboundMessageBytes?: number;
  maxPendingBytes?: number;
  maxPendingMessages?: number;
  maxPreauthenticationMessageBytes?: number;
}

export interface PairingChallenge {
  id: bigint;
  code: string;
  peer: string;
  expiresIn: number;
}

/** Sends and receives one JSON message per WebSocket text frame. */
export class WebSocketTransport implements Transport {
  readonly supportsDispatchGuard: true = true;
  private readonly lifecycle: WebSocketLifecycle;

  constructor(url: string | URL, options: WebSocketTransportOptions | WebSocketConstructor = {}) {
    const normalized: WebSocketTransportOptions = typeof options === "function"
      ? { WebSocket: options }
      : options;
    const Constructor = normalized.WebSocket ?? this.globalConstructor();
    const limits = resolveWebSocketLimits(normalized);
    const socket = new Constructor(url, normalized.protocols);
    this.lifecycle = new WebSocketLifecycle({
      socket,
      authToken: normalized.authToken,
      limits,
      createError: (message) => new Error(message),
      createAuthenticationRejectedError: () =>
        new CmuxAuthenticationRejectedError("WebSocket authentication rejected"),
      onPairingChallenge: normalized.onPairingChallenge,
      onPairingCredential: normalized.onPairingCredential,
      onAuthenticationRejected: normalized.onAuthenticationRejected,
    });
    this.lifecycle.attachListeners("injected WebSocket does not support event listeners");
  }

  send(json: string): void {
    this.lifecycle.sendCancellable(json, () => undefined);
  }

  sendCancellable(
    json: string,
    onDispatched: OnDispatched,
    dispatchGuard?: DispatchGuard,
  ): Unsubscribe {
    return this.lifecycle.sendCancellable(json, onDispatched, dispatchGuard);
  }

  onMessage(handler: (json: string) => void): Unsubscribe {
    return this.lifecycle.onMessage(handler);
  }

  onClose(handler: () => void): Unsubscribe {
    return this.lifecycle.onClose(handler);
  }

  onError(handler: (error: Error) => void): Unsubscribe {
    return this.lifecycle.onError(handler);
  }

  close(): void {
    this.lifecycle.close();
  }

  private globalConstructor(): WebSocketConstructor {
    const Constructor = (globalThis as typeof globalThis & { WebSocket?: WebSocketConstructor }).WebSocket;
    if (!Constructor) throw new Error("WebSocket is not available; inject a compatible constructor");
    return Constructor;
  }
}
