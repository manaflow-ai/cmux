// One WebSocket connection of a page to its cmux instance's daemon (cmux-tui spec/transports.md
// "WebSocket"): the same raw protocol-12 envelopes the app sends on the Unix socket, one JSON
// object per text frame. The first frame authenticates (unless a same-origin relay already
// authenticated upstream, `{ origin: true }`): the daemon credential, or a pairing request
// the person approves on a human surface of that instance (the TUI, the verified app); the approved
// pairing returns a reconnect credential. Credentials never go in a URL or a log line.
//
// The same protocol in every host: a plain browser tab, the app's web view, Chromium, GPUI
// (plans: hq .cmux-scratch/hq6d-channels-portable/ARCHITECTURE.md).

import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export interface DaemonError extends Error {
  code: string;
}

export type DaemonAuth =
  | { token: string }
  /** The page's own origin already authorized this socket: a same-origin relay that identified the
   *  person attaches the credential upstream, so the page sends no preamble and never holds it. */
  | { origin: true }
  | { pair: { onChallenge(code: string, expiresIn: number): void; onCredential(credential: string): void } };

type Pending = { resolve(data: unknown): void; reject(error: unknown): void };

/** The resource API's envelope (spec resource-api-v2.md), on the same connection as raw commands. */
const OPERATION_PROTOCOL = "cmux.protocol/2";
/** The envelope majors this page reads (RFD 0246 rule 2: a window, not an equality). */
const OPERATION_PROTOCOL_MIN = 2;
const OPERATION_PROTOCOL_MAX = 2;

/** The envelope's major (`cmux.protocol/N`), or null for anything else. */
export function operationProtocolMajor(protocol: unknown): number | null {
  if (typeof protocol !== "string") return null;
  const match = /^cmux\.protocol\/(\d{1,4})$/.exec(protocol);
  return match ? Number(match[1]) : null;
}

/** Whether an envelope's major is inside the window this page reads. */
export function speaksOperationProtocol(protocol: unknown): boolean {
  const major = operationProtocolMajor(protocol);
  return major !== null && major >= OPERATION_PROTOCOL_MIN && major <= OPERATION_PROTOCOL_MAX;
}
/** The longest a page waits for one operation's answer. */
const OPERATION_TIMEOUT_MS = 20_000;
/** The longest the WebSocket upgrade may take, and then the first command's answer (`identify`):
 *  a daemon on the same machine or tailnet answers both in milliseconds. Past either the connect
 *  fails (`unreachable`, `unresponsive`) and the caller's backoff tries again, instead of a page
 *  that stays on "connecting" with no error (the protocol adapter's 5 s, protocol/adapters/websocket.ts). */
export const CONNECT_TIMEOUT_MS = 8_000;
const NOOP = () => {};
const EMPTY_PARAMS: Record<string, unknown> = {};
const EMPTY_ERROR: { code?: unknown; message?: unknown } = {};

/** What the daemon says about itself (`identify`), read once as the connect's first command. */
export type DaemonIdentity = { capabilities?: string[] } & Record<string, unknown>;

function daemonError(code: string, message: string): DaemonError {
  const error = new Error(message) as DaemonError;
  error.name = "DaemonError";
  error.code = code;
  return error;
}

function scheduleVisibleTimeout(delayMs: number, onFire: () => void): () => void {
  const start = Date.now();
  let done = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe = NOOP;
  const finish = () => {
    if (done) return;
    done = true;
    timer = undefined;
    unsubscribe();
    onFire();
  };
  const arm = (now = Date.now(), initial = false) => {
    if (done || timer !== undefined || isPageHidden()) return;
    const remaining = Math.max(0, delayMs - Math.max(0, now - start));
    if (remaining === 0 && !initial) {
      finish();
      return;
    }
    // timeout: bound daemon socket upgrade/request/operation deadline while visible (hibernates while hidden)
    timer = setTimeout(() => {
      timer = undefined;
      if (!done && !isPageHidden()) finish();
    }, remaining);
  };
  arm(start, true);
  if (!done) {
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
        return;
      }
      arm();
    });
  }
  return () => {
    done = true;
    unsubscribe();
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };
}

export class DaemonSocket {
  private socket: WebSocket | null = null;
  private nextId = 1;
  private readonly pending = new Map<number, Pending>();
  private readonly operations = new Map<string, Pending>();
  private readonly listeners = new Set<(event: Record<string, unknown>) => void>();
  private listenerSnapshot: readonly ((event: Record<string, unknown>) => void)[] | null = null;
  private readonly closeListeners = new Set<(reason: string) => void>();
  private closeListenerSnapshot: readonly ((reason: string) => void)[] | null = null;
  private endpoint = "";
  private identified: DaemonIdentity = {};

  /** The WebSocket URL this connection opened (no credential in it): the daemon's origin, where
   * its listener also serves plain HTTP paths such as attachment download links. */
  get url(): string {
    return this.endpoint;
  }

  /** The daemon's `identify` answer, read by `connect`. */
  get identity(): DaemonIdentity {
    return this.identified;
  }

  /** Opens, authenticates and checks the daemon answers. Resolves once it answered `identify`,
   *  its first command; an open socket alone proves nothing (a daemon that stopped reading). */
  static async connect(url: string, auth: DaemonAuth, timeoutMs = CONNECT_TIMEOUT_MS): Promise<DaemonSocket> {
    const client = new DaemonSocket();
    try {
      await client.open(url, auth, timeoutMs);
      client.identified = await client.request<DaemonIdentity>("identify", {}, timeoutMs).catch((error: unknown) => {
        throw (error as DaemonError).code === "timeout" ? daemonError("unresponsive", (error as Error).message) : error;
      });
    } catch (error) {
      client.close();
      throw error;
    }
    return client;
  }

  private open(url: string, auth: DaemonAuth, timeoutMs: number): Promise<void> {
    return new Promise((resolve, reject) => {
      const socket = new WebSocket(url);
      this.socket = socket;
      this.endpoint = url;
      let ready = false;
      // The upgrade that never completes (a listener that accepted and stalled, a relay that holds
      // it): the socket is given up, and its late close changes nothing.
      const cancelUpgrade = scheduleVisibleTimeout(timeoutMs, () => {
        reject(daemonError("unreachable", `the WebSocket upgrade got no answer in ${timeoutMs} ms`));
        socket.close();
      });
      const upgraded = () => {
        cancelUpgrade();
      };
      socket.addEventListener("open", () => {
        upgraded();
        if ("origin" in auth) {
          // The relay authenticated upstream. If it attached no credential, the daemon closes on the
          // first protocol frame (1008, or another close code through the relay), which rejects
          // the identify below like a wrong token.
          ready = true;
          resolve();
        } else if ("token" in auth) {
          socket.send(JSON.stringify({ auth: { token: auth.token } }));
          // The token preamble gets no reply: the next frames are protocol frames. A wrong token
          // closes the socket with 1008 before the first reply, which rejects the identify below.
          ready = true;
          resolve();
        } else {
          socket.send(JSON.stringify({ pair: { request: true } }));
        }
      });
      socket.addEventListener("message", (event) => {
        let value: Record<string, unknown>;
        try {
          const parsed: unknown = JSON.parse(String(event.data));
          if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) return;
          value = parsed as Record<string, unknown>;
        } catch {
          return;
        }
        if (!ready && "pair" in auth) {
          const pairing = value.pairing as { code?: string; expires_in?: number } | undefined;
          const paired = value.paired as { credential?: string } | undefined;
          if (pairing?.code) auth.pair.onChallenge(pairing.code, pairing.expires_in ?? 60);
          else if (paired?.credential) {
            auth.pair.onCredential(paired.credential);
            ready = true;
            resolve();
          } else if (value.pairing_error) {
            const failure = value.pairing_error as { code?: string; message?: string };
            reject(daemonError(failure.code ?? "pairing_error", failure.message ?? "pairing failed"));
          }
          return;
        }
        this.receive(value);
      });
      socket.addEventListener("close", (event) => {
        upgraded();
        const reason = event.code === 1008 ? "authentication failed" : `closed (${event.code})`;
        if (!ready) reject(daemonError(event.code === 1008 ? "auth_rejected" : "unreachable", reason));
        const code = event.code === 1008 ? "auth_rejected" : "disconnected";
        const err = daemonError(code, reason);
        if (this.pending.size > 0) {
          const pendingWaiters = Array.from(this.pending.values());
          this.pending.clear();
          for (let i = 0; i < pendingWaiters.length; i += 1) pendingWaiters[i]!.reject(err);
        }
        if (this.operations.size > 0) {
          const opWaiters = Array.from(this.operations.values());
          this.operations.clear();
          for (let i = 0; i < opWaiters.length; i += 1) opWaiters[i]!.reject(err);
        }
        if (this.closeListeners.size === 1) {
          this.closeListeners.values().next().value!(reason);
        } else if (this.closeListeners.size > 1) {
          let closeSnap = this.closeListenerSnapshot;
          if (closeSnap === null) {
            closeSnap = Array.from(this.closeListeners);
            this.closeListenerSnapshot = closeSnap;
          }
          for (let i = 0; i < closeSnap.length; i += 1) closeSnap[i]!(reason);
        }
      });
    });
  }

  private receive(value: Record<string, unknown>): void {
    if (typeof value.event === "string") {
      if (this.listeners.size === 0) return;
      if (this.listeners.size === 1) {
        this.listeners.values().next().value!(value);
        return;
      }
      let snap = this.listenerSnapshot;
      if (snap === null) {
        snap = Array.from(this.listeners);
        this.listenerSnapshot = snap;
      }
      for (let i = 0; i < snap.length; i += 1) snap[i]!(value);
      return;
    }
    if (operationProtocolMajor(value.protocol) !== null && typeof value.id === "string") {
      const waiter = this.operations.get(value.id);
      if (!waiter) return;
      this.operations.delete(value.id);
      if (!speaksOperationProtocol(value.protocol)) {
        // Outside the window: a typed failure the caller can show, never a hang (RFD 0246 rule 7).
        waiter.reject(daemonError("version.incompatible", `the daemon answered in ${String(value.protocol)}`));
        return;
      }
      if (value.ok === true) waiter.resolve(value.result);
      else {
        const error = (value.error ?? EMPTY_ERROR) as { code?: unknown; message?: unknown };
        const code = String(error.code ?? "error");
        waiter.reject(daemonError(code, String(error.message ?? code)));
      }
      return;
    }
    const id = typeof value.id === "number" ? value.id : undefined;
    const waiter = id === undefined ? undefined : this.pending.get(id);
    if (!waiter || id === undefined) return;
    this.pending.delete(id);
    if (value.ok === true) waiter.resolve(value.data);
    else {
      const code = String(value.error_code ?? value.reason ?? "error");
      waiter.reject(daemonError(code, String(value.error ?? code)));
    }
  }

  /** One raw command; resolves to its `data`, rejects with the daemon's `error_code`. With
   *  `timeoutMs`, one left unanswered rejects with `timeout`, naming the command. */
  request<T = Record<string, unknown>>(
    cmd: string,
    params: Record<string, unknown> = EMPTY_PARAMS,
    timeoutMs?: number,
  ): Promise<T> {
    const socket = this.socket;
    if (!socket || socket.readyState !== WebSocket.OPEN)
      return Promise.reject(daemonError("disconnected", "not connected"));
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      const cancelTimer =
        timeoutMs === undefined
          ? undefined
          : scheduleVisibleTimeout(timeoutMs, () => {
              if (this.pending.delete(id)) reject(daemonError("timeout", `${cmd} got no answer in ${timeoutMs} ms`));
            });
      const settle = (done: () => void) => {
        cancelTimer?.();
        done();
      };
      this.pending.set(id, {
        resolve: (data) => settle(() => resolve(data as T)),
        reject: (error) => settle(() => reject(error)),
      });
      socket.send(JSON.stringify({ ...params, id, cmd }));
    });
  }

  /** One `cmux.protocol/2` operation (resource-api-v2.md); resolves to its `result`, rejects with
   *  the error's `code`. A mutation needs `idempotencyKey`. */
  operation<T = Record<string, unknown>>(
    operation: string,
    params: Record<string, unknown>,
    idempotencyKey?: string,
  ): Promise<T> {
    const socket = this.socket;
    if (!socket || socket.readyState !== WebSocket.OPEN)
      return Promise.reject(daemonError("disconnected", "not connected"));
    const id = `op-${this.nextId++}`;
    return new Promise<T>((resolve, reject) => {
      // An operation the daemon never answers ends here instead of hanging its caller.
      const cancelTimer = scheduleVisibleTimeout(OPERATION_TIMEOUT_MS, () => {
        if (this.operations.delete(id)) reject(daemonError("timeout", `${operation} got no answer`));
      });
      const settle = (done: () => void) => {
        cancelTimer();
        done();
      };
      this.operations.set(id, {
        resolve: (data) => settle(() => resolve(data as T)),
        reject: (error) => settle(() => reject(error)),
      });
      const frame: Record<string, unknown> = {
        protocol: OPERATION_PROTOCOL,
        type: "request",
        id,
        operation,
        params,
      };
      if (idempotencyKey) frame.idempotency_key = idempotencyKey;
      socket.send(JSON.stringify(frame));
    });
  }

  /** Every event frame (`{event: ...}`) of this connection. */
  onEvent(listener: (event: Record<string, unknown>) => void): () => void {
    this.listeners.add(listener);
    this.listenerSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenerSnapshot = null;
    };
  }

  onClose(listener: (reason: string) => void): () => void {
    this.closeListeners.add(listener);
    this.closeListenerSnapshot = null;
    return () => {
      if (this.closeListeners.delete(listener)) this.closeListenerSnapshot = null;
    };
  }

  close(): void {
    this.socket?.close();
  }
}
