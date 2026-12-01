// The page's requests to the native host: on the shared page host, `cmux.agent.*` calls
// (pageHostClient.ts); otherwise Swift's `agentSession` message handler, which answers
// `{ok: true, value}` or `{ok: false, error}`. The acpmux agent pane that served most of these is gone:
// a method no host serves rejects with a `NativeError` (never throws synchronously), so the chat
// components the Home and Chief pages reuse degrade instead of crashing.
// TODO(engine): route the chat UI's host calls to the cmux engine connection (lane E).
import { NativeError, type NativeErrorReply } from "./nativeError";
import { callPageHost, pageHostClient } from "./pageHostClient";
import { translate } from "./i18n";
import { takeEarlyReady } from "./chatSnapshot/earlyOpen";

type Reply<T> = { ok: true; value: T } | { ok: false; error?: NativeErrorReply };

/// A page that is not the app's pane (the guest page, guest/guestHost.ts) puts its own host in front
/// of every route: no page host, no WebKit handler, whatever the browser it runs in offers.
type NativeHost = (method: string, params: Record<string, unknown>) => Promise<unknown>;
let nativeHost: NativeHost | undefined;
export function setNativeHost(next: NativeHost | undefined): void {
  nativeHost = next;
}

/// Requests posted to the native host by method, since the last `takeNativePosts` (the benches: what a
/// keystroke asks of the app).
const nativePosts = new Map<string, number>();
/// The same counts without clearing them (idleProbe.ts: what an idle window asks of the app).
export function peekNativePosts(): Record<string, number> {
  return Object.fromEntries(nativePosts);
}
export function takeNativePosts(): Record<string, number> {
  const out = Object.fromEntries(nativePosts);
  nativePosts.clear();
  return out;
}

/// Whether this page can reach the app, including an injected host in tests.
export function hasNativeHost(): boolean {
  return !!(nativeHost || pageHostClient() || globalThis.window?.webkit?.messageHandlers?.agentSession);
}

/// Posts `method` to the native host. Rejects with a `NativeError` carrying the host's message and
/// error fields when it refuses, and when the page runs outside the app.
export function postNative<T>(method: string, params: Record<string, unknown> = {}): Promise<T> {
  nativePosts.set(method, (nativePosts.get(method) ?? 0) + 1);
  if (nativeHost) return nativeHost(method, params) as Promise<T>;
  // The page's first handshake, asked already by its boot script (chatSnapshot/earlyOpen.ts): its
  // answer, when the host took it; a refusal is asked again here, as a retry is.
  const early = method === "ready" && Object.keys(params).length === 0 ? takeEarlyReady() : undefined;
  if (early) return early.then((reply) => (reply.ok ? (reply.value as T) : postNative<T>(method, params)));
  const page = pageHostClient();
  if (page) return callPageHost<T>(page, method, params);
  const handler = window.webkit?.messageHandlers?.agentSession;
  if (!handler)
    return Promise.reject(
      new NativeError({ code: "native.not_connected", origin: "native" }, translate("error.nativeUnavailable")),
    );
  return Promise.resolve(handler.postMessage({ id: crypto.randomUUID(), method, params }) as unknown as Reply<T>).then(
    (reply) => {
      if (!reply.ok) throw new NativeError(reply.error);
      return reply.value;
    },
  );
}
