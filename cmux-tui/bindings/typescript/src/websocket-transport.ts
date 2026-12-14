import {
  CmuxAuthenticationRejectedError,
  CmuxConnectionError,
} from "./errors.js";
import { WebSocketLifecycle, resolveWebSocketLimits } from "./internal/websocket-lifecycle.js";
import type {
  DispatchGuard,
  OnDispatched,
  Transport,
  Unsubscribe,
} from "./transport.js";

interface WebSocketEventMap {
  open: unknown;
  message: { data: unknown };
  close: { code?: number; reason?: string };
  error: unknown;
}

/** Browser WebSocket subset, injectable for tests and compatible runtimes. */
export interface WebSocketLike {
  readonly readyState: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  addEventListener?<Kind extends keyof WebSocketEventMap>(
    type: Kind,
    listener: (event: WebSocketEventMap[Kind]) => void,
  ): void;
  removeEventListener?<Kind extends keyof WebSocketEventMap>(
    type: Kind,
    listener: (event: WebSocketEventMap[Kind]) => void,
  ): void;
  on?(type: string, listener: (...args: unknown[]) => void): void;
}

export interface WebSocketConstructor {
  new (url: string | URL, protocols?: string | string[]): WebSocketLike;
}

export interface WebSocketTransportOptions {
  readonly protocols?: string | string[];
  readonly authToken?: string;
  /** Called while the server waits for a trusted TUI to approve this connection. */
  readonly onPairingChallenge?: (challenge: PairingChallenge) => void;
  /** Receives the credential issued after approval for reconnects. */
  readonly onPairingCredential?: (credential: string) => void;
  /** Called when a supplied token or reconnect credential is rejected. */
  readonly onAuthenticationRejected?: () => void;
  readonly WebSocket?: WebSocketConstructor;
  readonly maxInboundMessageBytes?: number;
  readonly maxOutboundMessageBytes?: number;
  readonly maxPendingBytes?: number;
  readonly maxPendingMessages?: number;
  readonly maxPreauthenticationMessageBytes?: number;
}

export interface PairingChallenge {
  readonly code: string;
  readonly peer: string;
  readonly expiresIn: number;
}

/** Browser-safe text-frame transport with bounded pre-open buffering. */
export class WebSocketTransport implements Transport {
  readonly supportsDispatchGuard: true = true;
  private readonly lifecycle: WebSocketLifecycle;

  constructor(url: string | URL, options: WebSocketTransportOptions = {}) {
    const Constructor = options.WebSocket ?? globalWebSocket();
    const limits = resolveWebSocketLimits(options);
    const socket = new Constructor(url, options.protocols);
    this.lifecycle = new WebSocketLifecycle({
      socket,
      authToken: options.authToken,
      limits,
      createError: (message) => new CmuxConnectionError(message),
      createAuthenticationRejectedError: () =>
        new CmuxAuthenticationRejectedError("WebSocket authentication rejected"),
      onPairingChallenge: options.onPairingChallenge
        ? ({ code, peer, expiresIn }) =>
          options.onPairingChallenge?.({ code, peer, expiresIn })
        : undefined,
      onPairingCredential: options.onPairingCredential,
      onAuthenticationRejected: options.onAuthenticationRejected,
    });
    this.lifecycle.attachListeners("WebSocket does not support event listeners");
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
}

function globalWebSocket(): WebSocketConstructor {
  const Constructor = (
    globalThis as typeof globalThis & { WebSocket?: WebSocketConstructor }
  ).WebSocket;
  if (!Constructor) {
    throw new CmuxConnectionError(
      "WebSocket is unavailable; inject a compatible constructor",
    );
  }
  return Constructor;
}
