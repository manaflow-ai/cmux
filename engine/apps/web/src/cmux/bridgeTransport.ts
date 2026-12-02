// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * Page side of the cmux engine bridge (PLAN.md, "Page bridge").
 *
 * Inside the cmux app the page never opens a socket and never holds the engine token: the Swift
 * host owns the WebSocket and HTTP connections to the engine and attaches the bearer token. The
 * page talks to the host through the WKWebView message handler `cmuxEngine`:
 *
 *   page -> host  window.webkit.messageHandlers.cmuxEngine.postMessage(message)
 *     { type: "open",  id, path }                       path = "/ws?orchestrationProtocol=2..."
 *     { type: "send",  id, data }                       data = one text frame
 *     { type: "close", id, code?, reason? }
 *     { type: "http",  id, method, path, headers, body?, bodyEncoding? }
 *     { type: "host",  id, method, params? }            a call the host answers itself (networkAccessBridge.ts)
 *     { type: "workspace", id }                         the folder a new chat in this pane opens in
 *   host -> page  window.__cmuxEngineBridge.receive(message)
 *     { type: "open",    id }
 *     { type: "message", id, data }
 *     { type: "close",   id, code, reason }
 *     { type: "error",   id, message? }
 *     { type: "http",    id, status, headers, body?, bodyEncoding? }
 *     { type: "host",    id, ok, value?, message? }
 *     { type: "workspace", id?, folder, fromWorkspace, pending }  the answer; without an id, a change
 *                                       the host pushes (a prewarmed pane joined a workspace)
 *
 * `bodyEncoding: "base64"` marks a binary body (uploads, downloads); without it the body is text.
 *
 * Every engine URL the page builds uses the virtual origin `BRIDGE_HTTP_ORIGIN` /
 * `BRIDGE_WS_ORIGIN` (see environments/primary/target.ts). `installCmuxEngineBridge` wraps the
 * global `fetch` and `WebSocket` so requests to that origin travel over the bridge and every other
 * URL behaves as before. Outside the app (a plain browser in dev mode) nothing is installed.
 */

export const BRIDGE_HOST = "engine.cmux.invalid";
export const BRIDGE_HTTP_ORIGIN = `http://${BRIDGE_HOST}`;
export const BRIDGE_WS_ORIGIN = `ws://${BRIDGE_HOST}`;

type BridgeOutgoing =
  | { readonly type: "open"; readonly id: string; readonly path: string }
  | { readonly type: "send"; readonly id: string; readonly data: string }
  | {
      readonly type: "close";
      readonly id: string;
      readonly code?: number;
      readonly reason?: string;
    }
  | {
      readonly type: "http";
      readonly id: string;
      readonly method: string;
      readonly path: string;
      readonly headers: Record<string, string>;
      readonly body?: string;
      readonly bodyEncoding?: "base64";
    }
  | {
      readonly type: "host";
      readonly id: string;
      readonly method: string;
      readonly params?: unknown;
    }
  | { readonly type: "workspace"; readonly id: string };

export type BridgeIncoming =
  | { readonly type: "open"; readonly id: string }
  | { readonly type: "message"; readonly id: string; readonly data: string }
  | {
      readonly type: "close";
      readonly id: string;
      readonly code?: number;
      readonly reason?: string;
    }
  | { readonly type: "error"; readonly id: string; readonly message?: string }
  | {
      readonly type: "http";
      readonly id: string;
      readonly status: number;
      readonly headers?: Record<string, string>;
      readonly body?: string;
      readonly bodyEncoding?: "base64";
    }
  | {
      readonly type: "host";
      readonly id: string;
      readonly ok: boolean;
      readonly value?: unknown;
      readonly message?: string;
    }
  | {
      readonly type: "workspace";
      readonly id?: string;
      readonly folder: string;
      readonly fromWorkspace: boolean;
      readonly pending?: boolean;
    };

interface MessageHandler {
  postMessage(message: unknown): void;
}

declare global {
  interface Window {
    webkit?: { messageHandlers?: Record<string, MessageHandler | undefined> };
    __cmuxEngineBridge?: { receive(message: BridgeIncoming): void };
  }
}

function messageHandler(): MessageHandler | undefined {
  if (typeof window === "undefined") return undefined;
  return window.webkit?.messageHandlers?.cmuxEngine;
}

/** True inside the cmux app, where the host owns the engine connections. */
export function isCmuxEngineBridgeAvailable(): boolean {
  return messageHandler() !== undefined;
}

let nextId = 0;
const newId = (prefix: string) => `${prefix}-${Date.now().toString(36)}-${(nextId++).toString(36)}`;

function post(message: BridgeOutgoing): void {
  const handler = messageHandler();
  if (handler === undefined) throw new Error("The cmux engine bridge is not available.");
  handler.postMessage(message);
}

const sockets = new Map<string, CmuxBridgeWebSocket>();
const pendingHttp = new Map<
  string,
  { resolve: (response: Response) => void; reject: (error: unknown) => void; signal?: AbortSignal }
>();

const pendingHost = new Map<
  string,
  { resolve: (value: unknown) => void; reject: (error: unknown) => void }
>();

/**
 * Asks the host to run `method` itself (never forwarded to the engine), for the few settings only
 * the app owns, such as network access. Rejects with the host's message when it refuses.
 */
export function callCmuxHost(method: string, params?: unknown): Promise<unknown> {
  const id = newId("host");
  return new Promise<unknown>((resolve, reject) => {
    pendingHost.set(id, { resolve, reject });
    try {
      post({ type: "host", id, method, ...(params === undefined ? {} : { params }) });
    } catch (error) {
      pendingHost.delete(id);
      reject(error);
    }
  });
}

/** The folder a new chat in this pane opens in: the cmux workspace's folder, else the home folder. */
export interface CmuxWorkspaceFolder {
  readonly folder: string;
  /** False when the pane has no workspace folder and `folder` is the home folder. */
  readonly fromWorkspace: boolean;
  /**
   * True when the page must not open a new chat on its own: the pane has no workspace yet
   * (prewarmed: its folder comes as a push later), or it holds a chat or page the host opens.
   */
  readonly pending: boolean;
}

const pendingWorkspace = new Map<string, (folder: CmuxWorkspaceFolder | null) => void>();
const workspaceListeners = new Set<(folder: CmuxWorkspaceFolder) => void>();

/** Asks the host for the pane's folder. Null outside cmux or when the host does not answer in 5 s. */
export function requestCmuxWorkspaceFolder(): Promise<CmuxWorkspaceFolder | null> {
  if (!isCmuxEngineBridgeAvailable()) return Promise.resolve(null);
  const id = newId("workspace");
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (pendingWorkspace.delete(id)) resolve(null);
    }, 5000);
    pendingWorkspace.set(id, (folder) => {
      clearTimeout(timer);
      resolve(folder);
    });
    try {
      post({ type: "workspace", id });
    } catch {
      pendingWorkspace.delete(id);
      clearTimeout(timer);
      resolve(null);
    }
  });
}

/** Calls `listener` when the host says the pane's folder changed. Returns the unsubscribe. */
export function onCmuxWorkspaceFolderChange(
  listener: (folder: CmuxWorkspaceFolder) => void,
): () => void {
  workspaceListeners.add(listener);
  return () => workspaceListeners.delete(listener);
}

function receive(message: BridgeIncoming): void {
  if (message.type === "host") {
    const pending = pendingHost.get(message.id);
    if (pending === undefined) return;
    pendingHost.delete(message.id);
    if (message.ok) pending.resolve(message.value);
    else pending.reject(new Error(message.message ?? "The cmux app refused the request."));
    return;
  }
  if (message.type === "workspace") {
    if (typeof message.folder !== "string" || message.folder.length === 0) return;
    const folder = {
      folder: message.folder,
      fromWorkspace: message.fromWorkspace === true,
      pending: message.pending === true,
    };
    if (message.id === undefined) {
      for (const listener of workspaceListeners) listener(folder);
      return;
    }
    const pending = pendingWorkspace.get(message.id);
    pendingWorkspace.delete(message.id);
    pending?.(folder);
    return;
  }
  // A host without the workspace message answers an error: the page goes on without a folder.
  if (message.type === "error" && pendingWorkspace.has(message.id)) {
    const pending = pendingWorkspace.get(message.id);
    pendingWorkspace.delete(message.id);
    pending?.(null);
    return;
  }
  if (message.type === "http") {
    const pending = pendingHttp.get(message.id);
    if (pending === undefined) return;
    pendingHttp.delete(message.id);
    const body =
      message.body === undefined
        ? null
        : message.bodyEncoding === "base64"
          ? base64ToBytes(message.body)
          : message.body;
    // Response rejects a body on null-body statuses.
    const nullBody = message.status === 204 || message.status === 205 || message.status === 304;
    pending.resolve(
      new Response(nullBody ? null : body, {
        status: message.status,
        headers: message.headers ?? {},
      }),
    );
    return;
  }
  sockets.get(message.id)?.receiveFromHost(message);
}

function base64ToBytes(value: string): Uint8Array<ArrayBuffer> {
  const binary = atob(value);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  const chunk = 0x8000;
  for (let index = 0; index < bytes.length; index += chunk) {
    binary += String.fromCharCode(...bytes.subarray(index, index + chunk));
  }
  return btoa(binary);
}

function isBridgeUrl(url: URL): boolean {
  return url.hostname === BRIDGE_HOST;
}

function bridgePath(url: URL): string {
  return `${url.pathname}${url.search}`;
}

type Listener = (event: Event) => void;

/**
 * A WebSocket-compatible socket whose frames travel over the bridge. Text frames only: the engine
 * speaks JSON RPC over WebSocket text frames.
 */
export class CmuxBridgeWebSocket extends EventTarget {
  static readonly CONNECTING = 0;
  static readonly OPEN = 1;
  static readonly CLOSING = 2;
  static readonly CLOSED = 3;
  readonly CONNECTING = 0;
  readonly OPEN = 1;
  readonly CLOSING = 2;
  readonly CLOSED = 3;

  readonly url: string;
  readonly protocol = "";
  readonly extensions = "";
  readonly bufferedAmount = 0;
  binaryType: BinaryType = "blob";
  readyState = 0;

  onopen: Listener | null = null;
  onmessage: ((event: MessageEvent) => void) | null = null;
  onclose: ((event: CloseEvent) => void) | null = null;
  onerror: Listener | null = null;

  private readonly id: string;

  constructor(url: string | URL, _protocols?: string | string[]) {
    super();
    const parsed = new URL(url.toString());
    this.url = parsed.toString();
    this.id = newId("ws");
    sockets.set(this.id, this);
    post({ type: "open", id: this.id, path: bridgePath(parsed) });
  }

  send(data: string | ArrayBufferLike | Blob | ArrayBufferView): void {
    if (this.readyState === 0) {
      throw new DOMException("WebSocket is still connecting.", "InvalidStateError");
    }
    if (this.readyState !== 1) return;
    if (typeof data !== "string") {
      throw new TypeError("The cmux engine bridge carries text frames only.");
    }
    post({ type: "send", id: this.id, data });
  }

  close(code?: number, reason?: string): void {
    if (this.readyState === 2 || this.readyState === 3) return;
    this.readyState = 2;
    post({
      type: "close",
      id: this.id,
      ...(code === undefined ? {} : { code }),
      ...(reason === undefined ? {} : { reason }),
    });
  }

  /** Called by `window.__cmuxEngineBridge.receive` for this socket's id. */
  receiveFromHost(message: Exclude<BridgeIncoming, { type: "http" | "workspace" | "host" }>): void {
    switch (message.type) {
      case "open": {
        if (this.readyState !== 0) return;
        this.readyState = 1;
        this.dispatch(new Event("open"), this.onopen);
        return;
      }
      case "message": {
        if (this.readyState !== 1) return;
        this.dispatch(new MessageEvent("message", { data: message.data }), this.onmessage);
        return;
      }
      case "error": {
        this.dispatch(new Event("error"), this.onerror);
        return;
      }
      case "close": {
        if (this.readyState === 3) return;
        this.readyState = 3;
        sockets.delete(this.id);
        this.dispatch(
          new CloseEvent("close", {
            code: message.code ?? 1006,
            reason: message.reason ?? "",
            wasClean: message.code !== undefined && message.code !== 1006,
          }),
          this.onclose,
        );
        return;
      }
    }
  }

  private dispatch<E extends Event>(event: E, handler: ((event: E) => void) | null): void {
    handler?.call(this, event);
    this.dispatchEvent(event);
  }
}

async function encodeBody(
  body: BodyInit | null | undefined,
): Promise<{ body?: string; bodyEncoding?: "base64" }> {
  if (body === null || body === undefined) return {};
  if (typeof body === "string") return { body };
  if (body instanceof URLSearchParams) return { body: body.toString() };
  const bytes = new Uint8Array(await new Response(body).arrayBuffer());
  return { body: bytesToBase64(bytes), bodyEncoding: "base64" };
}

/** `fetch` for engine URLs: the host performs the request and attaches the token. */
export async function cmuxBridgeFetch(
  input: RequestInfo | URL,
  init?: RequestInit,
): Promise<Response> {
  const request = new Request(input, init);
  const url = new URL(request.url);
  const headers: Record<string, string> = {};
  request.headers.forEach((value, key) => {
    // The host attaches its own credentials; the page never forwards any.
    if (key === "authorization" || key === "cookie") return;
    headers[key] = value;
  });
  const hasBody = request.method !== "GET" && request.method !== "HEAD";
  const encoded = hasBody ? await encodeBody(await request.arrayBuffer()) : {};
  const id = newId("http");
  const signal = init?.signal ?? request.signal;
  if (signal?.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
  return new Promise<Response>((resolve, reject) => {
    pendingHttp.set(id, { resolve, reject, ...(signal ? { signal } : {}) });
    signal?.addEventListener(
      "abort",
      () => {
        if (!pendingHttp.delete(id)) return;
        reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
      },
      { once: true },
    );
    try {
      post({
        type: "http",
        id,
        method: request.method,
        path: bridgePath(url),
        headers,
        ...(encoded.body === undefined ? {} : { body: encoded.body }),
        ...(encoded.bodyEncoding === undefined ? {} : { bodyEncoding: encoded.bodyEncoding }),
      });
    } catch (error) {
      pendingHttp.delete(id);
      reject(error);
    }
  });
}

function requestUrl(input: RequestInfo | URL): URL | null {
  try {
    if (typeof input === "string") return new URL(input, window.location.href);
    if (input instanceof URL) return input;
    return new URL(input.url);
  } catch {
    return null;
  }
}

let installed = false;

/**
 * Installs the bridge when the host provides `cmuxEngine`: wraps `fetch` and `WebSocket` so engine
 * URLs go through the host, and defines `window.__cmuxEngineBridge.receive`. Returns whether the
 * bridge is active. Call once, before the app opens any engine connection.
 */
export function installCmuxEngineBridge(): boolean {
  if (installed) return true;
  if (!isCmuxEngineBridgeAvailable()) return false;
  installed = true;
  window.__cmuxEngineBridge = { receive };

  const nativeFetch = globalThis.fetch.bind(globalThis);
  globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
    const url = requestUrl(input);
    return url !== null && isBridgeUrl(url)
      ? cmuxBridgeFetch(input, init)
      : nativeFetch(input, init);
  }) as typeof fetch;

  const NativeWebSocket = globalThis.WebSocket;
  const BridgedWebSocket = function (url: string | URL, protocols?: string | string[]) {
    const parsed = new URL(url.toString(), window.location.href);
    return isBridgeUrl(parsed)
      ? new CmuxBridgeWebSocket(parsed, protocols)
      : new NativeWebSocket(url, protocols);
  } as unknown as typeof WebSocket;
  Object.assign(BridgedWebSocket, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 });
  BridgedWebSocket.prototype = NativeWebSocket.prototype;
  globalThis.WebSocket = BridgedWebSocket;
  return true;
}
